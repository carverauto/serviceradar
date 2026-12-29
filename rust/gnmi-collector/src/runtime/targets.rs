// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[allow(clippy::too_many_arguments)]
pub(super) async fn apply_desired_snapshot(
    worker_id: usize,
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    desired_by_key: &mut HashMap<String, (u64, DesiredTarget)>,
    key_by_device: &mut HashMap<String, String>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    snapshot: Vec<(String, u64, DesiredTarget)>,
) {
    let mut next_by_key: HashMap<String, (u64, DesiredTarget)> = HashMap::new();
    let mut next_by_device: HashMap<String, String> = HashMap::new();
    for (key, kv_rev, target) in snapshot {
        if usize::from(target.block_id()) % config.workers == worker_id {
            if let Some(prev_key) = next_by_device.get(&target.device_uid) {
                let prev_key = prev_key.clone();
                if let Some((prev_rev, _)) = next_by_key.get(&prev_key)
                    && *prev_rev >= kv_rev
                {
                    continue;
                }
                next_by_key.remove(&prev_key);
            }
            next_by_device.insert(target.device_uid.clone(), key.clone());
            next_by_key.insert(key, (kv_rev, target));
        }
    }
    *desired_by_key = next_by_key;
    *key_by_device = next_by_device;

    let stale_devices: Vec<String> = active_targets
        .keys()
        .filter(|dev| !key_by_device.contains_key(*dev))
        .cloned()
        .collect();
    if !stale_devices.is_empty() {
        let mut entries = Vec::with_capacity(stale_devices.len());
        for dev in stale_devices {
            if let Some(entry) = active_targets.remove(&dev) {
                entries.push(entry);
            }
        }
        stop_entries_concurrently(entries, Instant::now() + TASK_STOP_TIMEOUT, true).await;
    }

    let to_reconcile: Vec<DesiredTarget> =
        desired_by_key.values().map(|(_, t)| t.clone()).collect();
    for target in to_reconcile {
        reconcile_single_target(
            worker_id,
            config,
            leases,
            lease_mask,
            publisher,
            reconnect_gate,
            nats_client,
            counters,
            active_targets,
            target,
        )
        .await;
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn handle_dialout_arrival(
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    desired_by_key: &HashMap<String, (u64, DesiredTarget)>,
    key_by_device: &HashMap<String, String>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    arrival: DialOutArrival,
) {
    if !leases.holds_device(&arrival.device_uid) || !lease_mask.holds_device(&arrival.device_uid) {
        let _ = arrival.cancel_tx.send(true);
        return;
    }
    let Some(desired) = key_by_device
        .get(&arrival.device_uid)
        .and_then(|k| desired_by_key.get(k))
        .map(|(_, t)| t.clone())
    else {
        let _ = arrival.cancel_tx.send(true);
        return;
    };
    if !desired.enabled
        || desired.connection_mode != TargetConnectMode::DialOutGrpctunnel
        || desired.device_uid != arrival.device_uid
        || desired.dialout_lookup_key() != arrival.tunnel_target_id
        || desired.dialout_peer_identity() != arrival.desired.dialout_peer_identity()
    {
        let _ = arrival.cancel_tx.send(true);
        return;
    }
    let peer_identity = arrival.desired.dialout_peer_identity().to_owned();
    stop_active_target(active_targets, &arrival.device_uid).await;
    spawn_dialout_target_task(
        config,
        lease_mask,
        publisher,
        reconnect_gate,
        nats_client,
        counters,
        active_targets,
        desired,
        arrival.tunnel_target_id,
        peer_identity,
        DialOutSource::Duplex(arrival.tunnel_io),
        arrival.cancel_tx,
    );
}

enum DialOutSource {
    Duplex(tokio::io::DuplexStream),
    Attached(tonic::transport::Channel),
}

pub(super) fn prune_finished_targets(active_targets: &mut HashMap<String, ActiveTarget>) {
    let finished: Vec<String> = active_targets
        .iter()
        .filter(|(_, entry)| entry.task.is_finished())
        .map(|(dev, _)| dev.clone())
        .collect();
    for dev in finished {
        if let Some(entry) = active_targets.remove(&dev) {
            let _ = entry.cancel_tx.send(true);
            if let Some(dialout) = entry.dialout {
                let _ = dialout.tunnel_cancel.send(true);
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn reconcile_single_target(
    worker_id: usize,
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
) {
    let device_uid = desired.device_uid.clone();
    if active_targets
        .get(&device_uid)
        .is_some_and(|e| e.task.is_finished())
        && let Some(dead) = active_targets.remove(&device_uid)
        && let Some(dialout) = dead.dialout
    {
        let _ = dialout.tunnel_cancel.send(true);
    }

    if !desired.enabled
        || !leases.holds_block(desired.block_id())
        || !lease_mask.holds(desired.block_id())
    {
        stop_active_target(active_targets, &device_uid).await;
        return;
    }

    let desired_max_bytes = desired
        .profile
        .max_bytes
        .map_or(config.batch.max_bytes, |b| b.min(config.batch.max_bytes));
    if let Some(existing) = active_targets.get_mut(&device_uid)
        && existing.desired.stream_config_eq(&desired)
        && existing.effective_max_bytes <= config.batch.max_bytes
    {
        if existing.desired.credential_grant != desired.credential_grant {
            let _ = existing.grant_tx.send(desired.credential_grant.clone());
        }
        existing.desired = desired;
        return;
    }

    if desired.connection_mode == TargetConnectMode::DialOutGrpctunnel {
        if let Some(mut entry) = active_targets.remove(&device_uid) {
            let same_dialout_identity = entry.desired.connection_mode
                == TargetConnectMode::DialOutGrpctunnel
                && entry.dialout.as_ref().is_some_and(|t| {
                    t.tunnel_target_id == desired.dialout_lookup_key()
                        && t.peer_identity == desired.dialout_peer_identity()
                });
            let mut dialout = entry.dialout.take();
            let _ = entry.cancel_tx.send(true);
            if !same_dialout_identity && let Some(ref tunnel) = dialout {
                let _ = tunnel.tunnel_cancel.send(true);
            }
            terminate_task(entry.task, Instant::now() + TASK_STOP_TIMEOUT).await;
            if same_dialout_identity && dialout.as_ref().is_some_and(|t| !*t.tunnel_cancel.borrow())
            {
                let tunnel = dialout.take().expect("checked present");
                let attached = tunnel.channel.borrow().clone();
                if let Some(channel) = attached {
                    debug!(worker_id, device_uid = %device_uid, "restarting dial-out gNMI Subscribe on live tunnel with updated profile");
                    spawn_dialout_target_task(
                        config,
                        lease_mask,
                        publisher,
                        reconnect_gate,
                        nats_client,
                        counters,
                        active_targets,
                        desired,
                        tunnel.tunnel_target_id,
                        tunnel.peer_identity,
                        DialOutSource::Attached(channel),
                        tunnel.tunnel_cancel,
                    );
                    return;
                }
                let _ = tunnel.tunnel_cancel.send(true);
            } else if let Some(tunnel) = dialout {
                let _ = tunnel.tunnel_cancel.send(true);
            }
        }
        return;
    }

    stop_active_target(active_targets, &device_uid).await;
    debug!(worker_id, device_uid = %device_uid, max_bytes = desired_max_bytes, "starting dial-in gNMI target task");
    spawn_dialin_target_task(
        config,
        lease_mask,
        publisher,
        reconnect_gate,
        nats_client,
        counters,
        active_targets,
        desired,
    );
}

async fn terminate_task(mut task: JoinHandle<()>, deadline: Instant) {
    if tokio::time::timeout_at(deadline.into(), &mut task)
        .await
        .is_err()
    {
        task.abort();
        let _ = task.await;
    }
}

pub(super) async fn terminate_tasks_concurrently(tasks: Vec<JoinHandle<()>>, deadline: Instant) {
    if tasks.is_empty() {
        return;
    }
    join_all(tasks.into_iter().map(|t| terminate_task(t, deadline))).await;
}

async fn stop_entries_concurrently(
    entries: Vec<ActiveTarget>,
    deadline: Instant,
    close_tunnels: bool,
) {
    if entries.is_empty() {
        return;
    }
    let mut tasks = Vec::with_capacity(entries.len());
    for entry in entries {
        let _ = entry.cancel_tx.send(true);
        if close_tunnels && let Some(dialout) = entry.dialout {
            let _ = dialout.tunnel_cancel.send(true);
        }
        tasks.push(entry.task);
    }
    terminate_tasks_concurrently(tasks, deadline).await;
}

pub(super) async fn stop_active_target(
    active_targets: &mut HashMap<String, ActiveTarget>,
    device_uid: &str,
) {
    if let Some(entry) = active_targets.remove(device_uid) {
        stop_entries_concurrently(vec![entry], Instant::now() + TASK_STOP_TIMEOUT, true).await;
    }
}

pub(super) async fn stop_targets_for_blocks(
    active_targets: &mut HashMap<String, ActiveTarget>,
    blocks: &[u16],
    timeout_dur: Duration,
) {
    if blocks.is_empty() {
        return;
    }
    let block_set: HashSet<u16> = blocks.iter().copied().collect();
    let to_stop: Vec<String> = active_targets
        .iter()
        .filter(|(_, t)| block_set.contains(&t.desired.block_id()))
        .map(|(dev, _)| dev.clone())
        .collect();
    let mut entries = Vec::with_capacity(to_stop.len());
    for dev in to_stop {
        if let Some(entry) = active_targets.remove(&dev) {
            entries.push(entry);
        }
    }
    stop_entries_concurrently(entries, Instant::now() + timeout_dur, true).await;
}

pub(super) async fn stop_all_active_targets(
    active_targets: &mut HashMap<String, ActiveTarget>,
    deadline: Instant,
) {
    let entries: Vec<ActiveTarget> = active_targets.drain().map(|(_, e)| e).collect();
    stop_entries_concurrently(entries, deadline, true).await;
}

#[allow(clippy::too_many_arguments)]
fn spawn_dialin_target_task(
    config: &DaemonConfig,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
) {
    let (cancel_tx, cancel_rx) = watch::channel(false);
    let (grant_tx, grant_rx) = watch::channel(desired.credential_grant.clone());
    let device_uid = desired.device_uid.clone();
    let effective_max_bytes = desired
        .profile
        .max_bytes
        .map_or(config.batch.max_bytes, |b| b.min(config.batch.max_bytes));
    let cfg = config.clone();
    let mask = Arc::clone(lease_mask);
    let pub_handle = publisher.clone();
    let gate = reconnect_gate.clone();
    let nats = nats_client.clone();
    let ctrs = Rc::clone(counters);
    let desired_clone = desired.clone();

    let task = tokio::task::spawn_local(async move {
        run_dialin_target_loop(
            cfg,
            desired_clone,
            mask,
            pub_handle,
            gate,
            nats,
            ctrs,
            cancel_rx,
            grant_rx,
        )
        .await;
    });

    active_targets.insert(
        device_uid,
        ActiveTarget {
            desired,
            effective_max_bytes,
            cancel_tx,
            grant_tx,
            dialout: None,
            task,
        },
    );
}

#[allow(clippy::too_many_arguments)]
fn spawn_dialout_target_task(
    config: &DaemonConfig,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
    tunnel_target_id: String,
    peer_identity: String,
    source: DialOutSource,
    tunnel_cancel: watch::Sender<bool>,
) {
    let (cancel_tx, mut cancel_rx) = watch::channel(false);
    let (grant_tx, grant_rx) = watch::channel(desired.credential_grant.clone());
    let device_uid = desired.device_uid.clone();
    let effective_max_bytes = desired
        .profile
        .max_bytes
        .map_or(config.batch.max_bytes, |b| b.min(config.batch.max_bytes));
    let cfg = config.clone();
    let mask = Arc::clone(lease_mask);
    let pub_handle = publisher.clone();
    let gate = reconnect_gate.clone();
    let nats = nats_client.clone();
    let ctrs = Rc::clone(counters);
    let desired_clone = desired.clone();
    let session_peer_identity = peer_identity.clone();
    let channel_slot = Rc::new(RefCell::new(match &source {
        DialOutSource::Duplex(_) => None,
        DialOutSource::Attached(ch) => Some(ch.clone()),
    }));
    let session_channel_slot = Rc::clone(&channel_slot);
    let session_tunnel_cancel = tunnel_cancel.clone();
    let mut arrival_cancel = tunnel_cancel.subscribe();

    let task = tokio::task::spawn_local(async move {
        let (merged_tx, merged_rx) = watch::channel(false);
        let merger = tokio::task::spawn_local(async move {
            tokio::select! {
                _ = cancel_rx.wait_for(|&c| c) => {}
                _ = arrival_cancel.wait_for(|&c| c) => {}
            }
            let _ = merged_tx.send(true);
        });
        let channel = match source {
            DialOutSource::Attached(ch) => ch,
            DialOutSource::Duplex(tunnel_io) => {
                let stream_win = desired_clone
                    .profile
                    .stream_window_bytes
                    .unwrap_or(256 * 1024);
                let conn_win = desired_clone
                    .profile
                    .connection_window_bytes
                    .unwrap_or(1024 * 1024);
                let mut attach_cancel = merged_rx.clone();
                let res = tokio::select! {
                    biased;
                    _ = attach_cancel.wait_for(|&c| c) => {
                        merger.abort();
                        return;
                    }
                    r = attach_dialout_channel(tunnel_io, stream_win, conn_win) => r,
                };
                match res {
                    Ok(ch) => {
                        *session_channel_slot.borrow_mut() = Some(ch.clone());
                        ch
                    }
                    Err(err) => {
                        warn!(device_uid = %desired_clone.device_uid, error = %format!("{err:#}"), "dial-out HTTP/2 attach on worker failed");
                        let _ = session_tunnel_cancel.send(true);
                        merger.abort();
                        return;
                    }
                }
            }
        };
        run_dialout_session(
            cfg,
            desired_clone,
            session_peer_identity,
            mask,
            channel,
            session_tunnel_cancel,
            pub_handle,
            gate,
            nats,
            ctrs,
            merged_rx,
            grant_rx,
        )
        .await;
        merger.abort();
    });

    active_targets.insert(
        device_uid,
        ActiveTarget {
            desired,
            effective_max_bytes,
            cancel_tx,
            grant_tx,
            dialout: Some(DialOutTunnelHandle {
                tunnel_target_id,
                peer_identity,
                channel: channel_slot,
                tunnel_cancel,
            }),
            task,
        },
    );
}

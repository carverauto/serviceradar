// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_worker(
    worker_id: usize,
    mut config: DaemonConfig,
    nats_cfg: ValidatedNatsEndpoint,
    lease_mask: Arc<LeaseOwnershipMask>,
    mut dialout_rx: mpsc::Receiver<DialOutArrival>,
    mut desired_rx: mpsc::Receiver<WorkerDesiredMsg>,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let Some(nats_client) =
        connect_nats_until_shutdown(&config, &nats_cfg, &format!("core-{worker_id}"), &mut stop)
            .await
    else {
        return Ok(());
    };
    let js: JsContext = async_nats::jetstream::new(nats_client.clone());

    let publisher = match connect_push_publisher(&nats_cfg, &mut stop).await {
        Some(p) => p,
        None => return Ok(()),
    };
    let reconnect_gate = ReconnectGate::default();
    let base_max_bytes = config.batch.max_bytes;
    config.batch.max_bytes =
        effective_batch_max_bytes(base_max_bytes, &publisher, &config.metrics_stream)?;

    // Each worker multiplexes bounded event deliveries on its existing
    // publisher. Subscriptions never wait for the corresponding PubAcks.
    let (events, event_driver) = EventOutput::start(&config, publisher.clone());
    let nats_client = WorkerNats {
        control: nats_client,
        events,
    };

    let mut leases = PoolLeaseManager::new(
        worker_id,
        config.workers,
        &config.pool_id,
        &config.replica_id,
        &config.lease_bucket,
        config.lease_ttl,
        config.lease_renew_interval,
    );

    let mut active_targets: HashMap<String, ActiveTarget> = HashMap::new();
    let mut desired_by_key: HashMap<String, (u64, DesiredTarget)> = HashMap::new();
    let mut key_by_device: HashMap<String, String> = HashMap::new();
    let counters = Rc::new(RefCell::new(WorkerCounters::default()));

    let mut reconcile_tick = tokio::time::interval(Duration::from_secs(1));
    reconcile_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_telemetry_tick = tokio::time::interval(config.self_telemetry_interval);
    self_telemetry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_id_gen = IngressIdGenerator::new();
    let mut self_buf = BytesMut::with_capacity(SELF_TELEMETRY_BATCH_CONFIG.max_bytes);
    let self_device = format!("gnmi-collector:{}:{}", config.pool_id, config.replica_id);
    let self_route = Route::new(&config.partition, &config.replica_id, &self_device).ok();
    let mut self_builder = self_route
        .as_ref()
        .map(|r| build_self_telemetry_builder(r, config.batch.max_bytes));
    let worker_label = format!("core-{worker_id}");

    let mut pub_backoff = Duration::from_millis(250);
    let mut next_pub_reconnect: Option<Instant> = None;
    let pub_reconnect_sleep = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(pub_reconnect_sleep);
    let mut pub_reconnect_armed_at: Option<Instant> = None;
    let mut reconnect_stop = stop.clone();
    let mut last_pub_gen = publisher.generation();
    let mut fatal_err: Option<anyhow::Error> = None;

    loop {
        sync_sleep(
            pub_reconnect_sleep.as_mut(),
            &mut pub_reconnect_armed_at,
            next_pub_reconnect,
        );
        tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => {
                info!(worker_id, "worker received shutdown; closing active subscriptions and releasing block leases");
                break;
            }
            Some(msg) = desired_rx.recv() => {
                match msg {
                    WorkerDesiredMsg::Snapshot(snapshot) => {
                        apply_desired_snapshot(
                            worker_id,
                            &config,
                            &leases,
                            &lease_mask,
                            &publisher,
                            &reconnect_gate,
                            &nats_client,
                            &counters,
                            &mut desired_by_key,
                            &mut key_by_device,
                            &mut active_targets,
                            snapshot,
                        )
                        .await;
                    }
                    WorkerDesiredMsg::Event(DesiredEvent::Upsert { key, kv_revision, target }) => {
                        if let Some((prev_rev, _)) = desired_by_key.get(&key)
                            && kv_revision <= *prev_rev
                        {
                            continue;
                        }
                        if let Some((_, old)) = desired_by_key.remove(&key) {
                            let old_dev = old.device_uid;
                            if old_dev != target.device_uid
                                || usize::from(target.block_id()) % config.workers != worker_id
                            {
                                if key_by_device.get(&old_dev).is_some_and(|k| k == &key) {
                                    key_by_device.remove(&old_dev);
                                }
                                stop_active_target(&mut active_targets, &old_dev).await;
                            }
                        }
                        let block = target.block_id();
                        if usize::from(block) % config.workers == worker_id {
                            if let Some(prev_key) = key_by_device.get(&target.device_uid)
                                && prev_key != &key
                            {
                                let prev_key = prev_key.clone();
                                desired_by_key.remove(&prev_key);
                            }
                            desired_by_key.insert(key.clone(), (kv_revision, (*target).clone()));
                            key_by_device.insert(target.device_uid.clone(), key);
                            reconcile_single_target(
                                worker_id,
                                &config,
                                &leases,
                                &lease_mask,
                                &publisher,
                                &reconnect_gate,
                                &nats_client,
                                &counters,
                                &mut active_targets,
                                *target,
                            )
                            .await;
                        }
                    }
                    WorkerDesiredMsg::Event(DesiredEvent::Delete { key, kv_revision }) => {
                        let should_remove = desired_by_key
                            .get(&key)
                            .is_some_and(|(prev_rev, _)| kv_revision >= *prev_rev);
                        if should_remove && let Some((_, old)) = desired_by_key.remove(&key) {
                            if key_by_device.get(&old.device_uid).is_some_and(|k| k == &key) {
                                key_by_device.remove(&old.device_uid);
                            }
                            stop_active_target(&mut active_targets, &old.device_uid).await;
                        }
                    }
                }
            }
            Some(arrival) = dialout_rx.recv() => {
                handle_dialout_arrival(
                    &config,
                    &leases,
                    &lease_mask,
                    &publisher,
                    &reconnect_gate,
                    &nats_client,
                    &counters,
                    &desired_by_key,
                    &key_by_device,
                    &mut active_targets,
                    arrival,
                )
                .await;
            }
            _ = reconcile_tick.tick() => {
                prune_finished_targets(&mut active_targets);

                let cur_pub_gen = publisher.generation();
                if cur_pub_gen != last_pub_gen && publisher.is_connected() {
                    last_pub_gen = cur_pub_gen;
                    if let Err(err) = apply_reconnected_max_bytes(
                        worker_id,
                        base_max_bytes,
                        &mut config,
                        &publisher,
                        &leases,
                        &lease_mask,
                        &reconnect_gate,
                        &nats_client,
                        &counters,
                        &desired_by_key,
                        &key_by_device,
                        &mut active_targets,
                        self_route.as_ref(),
                        &mut self_builder,
                    )
                    .await
                    {
                        fatal_err = Some(err);
                        break;
                    }
                }

                let expired_first = leases.prune_expired(&lease_mask);
                if !expired_first.is_empty() {
                    stop_targets_for_blocks(&mut active_targets, &expired_first, TASK_STOP_TIMEOUT)
                        .await;
                }

                let kv_budget = config.lease_renew_interval.min(Duration::from_secs(5));
                let mut acquired = Vec::new();
                let mut lost = Vec::new();
                let mut reconcile_timed_out = false;
                match tokio::time::timeout(kv_budget, leases.reconcile(&js, &lease_mask)).await {
                    Ok((a, l)) => {
                        acquired.extend(a);
                        lost.extend(l);
                    }
                    Err(_) => {
                        reconcile_timed_out = true;
                        warn!(worker_id, "lease reconcile timed out; recovering pending events and pruning expired leases");
                        leases.take_pending(&mut acquired, &mut lost);
                        lost.extend(leases.prune_expired(&lease_mask));
                    }
                }
                match tokio::time::timeout(kv_budget, leases.renew_due(&lease_mask)).await {
                    Ok(renew_lost) => lost.extend(renew_lost),
                    Err(_) => {
                        warn!(worker_id, "lease renewal timed out; recovering pending events and pruning expired leases");
                        leases.take_pending(&mut acquired, &mut lost);
                        lost.extend(leases.prune_expired(&lease_mask));
                    }
                }
                lost.extend(leases.prune_expired(&lease_mask));
                lost.extend(leases.draining.iter().copied());
                lost.sort_unstable();
                lost.dedup();

                if !lost.is_empty() {
                    stop_targets_for_blocks(&mut active_targets, &lost, TASK_STOP_TIMEOUT).await;
                }
                if !leases.draining.is_empty() {
                    let _ =
                        tokio::time::timeout(kv_budget, leases.release_draining(&lease_mask)).await;
                }
                if reconcile_timed_out || !acquired.is_empty() {
                    let acq_set: HashSet<u16> = acquired.into_iter().collect();
                    let to_start: Vec<DesiredTarget> = desired_by_key
                        .values()
                        .filter(|(_, t)| {
                            acq_set.contains(&t.block_id())
                                || (reconcile_timed_out
                                    && t.enabled
                                    && t.connection_mode == TargetConnectMode::DialIn
                                    && leases.holds_block(t.block_id()))
                        })
                        .map(|(_, t)| t.clone())
                        .collect();
                    for t in to_start {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &lease_mask,
                            &publisher,
                            &reconnect_gate,
                            &nats_client,
                            &counters,
                            &mut active_targets,
                            t,
                        )
                        .await;
                    }
                }
            }
            _ = self_telemetry_tick.tick() => {
                if let (Some(route), Some(builder)) = (self_route.as_ref(), self_builder.as_mut()) {
                    let snapshot = *counters.borrow();
                    tokio::select! {
                        biased;
                        _ = reconnect_stop.wait_for(|&s| s) => break,
                        () = emit_self_telemetry(
                            route,
                            builder,
                            &publisher,
                            &config.metrics_stream,
                            &worker_label,
                            &snapshot,
                            &mut self_id_gen,
                            &mut self_buf,
                        ) => {}
                    }
                }
            }
            _ = pub_reconnect_sleep.as_mut(), if pub_reconnect_armed_at.is_some() => {
                pub_reconnect_armed_at = None;
                next_pub_reconnect = None;
                let res = tokio::select! {
                    biased;
                    _ = reconnect_stop.wait_for(|&s| s) => break,
                    r = reconnect_gate.reconnect_once(&publisher) => r,
                };
                match res {
                    Ok(()) => {
                        pub_backoff = Duration::from_millis(250);
                        last_pub_gen = publisher.generation();
                        match apply_reconnected_max_bytes(
                            worker_id,
                            base_max_bytes,
                            &mut config,
                            &publisher,
                            &leases,
                            &lease_mask,
                            &reconnect_gate,
                            &nats_client,
                            &counters,
                            &desired_by_key,
                            &key_by_device,
                            &mut active_targets,
                            self_route.as_ref(),
                            &mut self_builder,
                        )
                        .await
                        {
                            Ok(()) => {}
                            Err(err) => {
                                fatal_err = Some(err);
                                break;
                            }
                        }
                    }
                    Err(err) if is_fatal_publish_error(&err) => {
                        error!(worker_id, error = %err, "unrecoverable publisher auth/protocol error");
                        fatal_err = Some(anyhow::Error::msg(err));
                        break;
                    }
                    Err(err) => {
                        warn!(worker_id, error = %err, retry_ms = pub_backoff.as_millis() as u64, "in-place publisher reconnect failed; retrying");
                        next_pub_reconnect = Some(Instant::now() + pub_backoff);
                        pub_backoff = (pub_backoff * 2).min(Duration::from_secs(10));
                    }
                }
            }
            idle_res = publisher.drive_idle(), if next_pub_reconnect.is_none() => {
                if let Err(err) = idle_res {
                    if is_fatal_publish_error(&err) {
                        error!(worker_id, error = %err, "fatal publisher error; stopping worker targets");
                        fatal_err = Some(anyhow::Error::msg(err));
                        break;
                    }
                    warn!(worker_id, error = %err, "jetstream-push publisher disconnected; reconnecting in-place without tearing down healthy gNMI streams");
                    let res = tokio::select! {
                        biased;
                        _ = reconnect_stop.wait_for(|&s| s) => break,
                        r = reconnect_gate.reconnect_once(&publisher) => r,
                    };
                    match res {
                        Ok(()) => {
                            pub_backoff = Duration::from_millis(250);
                            last_pub_gen = publisher.generation();
                            match apply_reconnected_max_bytes(
                                worker_id,
                                base_max_bytes,
                                &mut config,
                                &publisher,
                                &leases,
                                &lease_mask,
                                &reconnect_gate,
                                &nats_client,
                                &counters,
                                &desired_by_key,
                                &key_by_device,
                                &mut active_targets,
                                self_route.as_ref(),
                                &mut self_builder,
                            )
                            .await
                            {
                                Ok(()) => {}
                                Err(err) => {
                                    fatal_err = Some(err);
                                    break;
                                }
                            }
                        }
                        Err(err) if is_fatal_publish_error(&err) => {
                            error!(worker_id, error = %err, "unrecoverable publisher auth/protocol error");
                            fatal_err = Some(anyhow::Error::msg(err));
                            break;
                        }
                        Err(err) => {
                            warn!(worker_id, error = %err, retry_ms = pub_backoff.as_millis() as u64, "in-place publisher reconnect failed; scheduling retry");
                            next_pub_reconnect = Some(Instant::now() + pub_backoff);
                            pub_backoff = (pub_backoff * 2).min(Duration::from_secs(10));
                        }
                    }
                }
            }
        }
    }

    let deadline = Instant::now() + config.shutdown_drain_timeout;
    let target_stop_deadline = (Instant::now() + config.shutdown_drain_timeout / 2).min(deadline);
    stop_all_active_targets(&mut active_targets, target_stop_deadline).await;
    leases
        .release_all_with_deadline(deadline, &lease_mask)
        .await;
    drop(nats_client);
    let drained = events::drain(event_driver, deadline, "gNMI event acknowledgements").await;
    match fatal_err {
        Some(err) => Err(err),
        None => drained,
    }
}

#[allow(clippy::too_many_arguments)]
async fn apply_reconnected_max_bytes(
    worker_id: usize,
    base_max_bytes: usize,
    config: &mut DaemonConfig,
    publisher: &Publisher,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    reconnect_gate: &ReconnectGate,
    nats_client: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    desired_by_key: &HashMap<String, (u64, DesiredTarget)>,
    key_by_device: &HashMap<String, String>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    self_route: Option<&Route>,
    self_builder: &mut Option<BatchBuilder>,
) -> Result<()> {
    let new_max_bytes =
        effective_batch_max_bytes(base_max_bytes, publisher, &config.metrics_stream)?;
    if new_max_bytes < config.batch.max_bytes {
        warn!(
            worker_id,
            prev_max_bytes = config.batch.max_bytes,
            new_max_bytes,
            "broker lowered max_payload after reconnect; re-clamping affected targets"
        );
        config.batch.max_bytes = new_max_bytes;
        *self_builder = self_route.map(|r| build_self_telemetry_builder(r, new_max_bytes));
        let affected: Vec<DesiredTarget> = active_targets
            .iter()
            .filter(|(_, entry)| entry.effective_max_bytes > new_max_bytes)
            .filter_map(|(dev, _)| {
                key_by_device
                    .get(dev)
                    .and_then(|k| desired_by_key.get(k))
                    .map(|(_, t)| t.clone())
            })
            .collect();
        for t in affected {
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
                t,
            )
            .await;
        }
    }
    Ok(())
}

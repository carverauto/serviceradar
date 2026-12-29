// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_worker(
    worker_id: usize,
    mut config: DaemonConfig,
    nats_cfg: ValidatedNatsEndpoint,
    lease_mask: Arc<LeaseOwnershipMask>,
    dialout_index: Arc<DialOutTargetIndex>,
    mut dialout_rx: mpsc::Receiver<DialOutArrival>,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let Some(nats_client) =
        connect_nats_until_shutdown(&config, &nats_cfg, &format!("core-{worker_id}"), &mut stop)
            .await
    else {
        return Ok(());
    };
    let js: JsContext = async_nats::jetstream::new(nats_client.clone());

    let mut publisher = match connect_push_publisher(&nats_cfg, &mut stop).await {
        Some(p) => p,
        None => return Ok(()),
    };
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

    let mut watcher = match DesiredWatcher::bind_with_snapshot(
        &js,
        &config.desired_bucket,
        &config.pool_id,
    )
    .await
    {
        Ok((w, snapshot)) => {
            apply_desired_snapshot(
                worker_id,
                &config,
                &leases,
                &lease_mask,
                &dialout_index,
                &publisher,
                &nats_client,
                &counters,
                &mut desired_by_key,
                &mut key_by_device,
                &mut active_targets,
                snapshot,
            )
            .await;
            Some(w)
        }
        Err(err) => {
            warn!(worker_id, bucket = %config.desired_bucket, error = %err, "desired KV bucket unavailable on startup; will retry");
            None
        }
    };

    let mut reconcile_tick = tokio::time::interval(Duration::from_secs(1));
    reconcile_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut desired_retry_tick = tokio::time::interval(Duration::from_secs(2));
    desired_retry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_telemetry_tick = tokio::time::interval(config.self_telemetry_interval);
    self_telemetry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_id_gen = IngressIdGenerator::new();
    let mut self_buf = BytesMut::with_capacity(4096);
    let self_device = format!("gnmi-collector:{}:{}", config.pool_id, config.replica_id);
    let self_route = Route::new(&config.partition, &config.replica_id, &self_device).ok();
    let mut self_builder = self_route
        .as_ref()
        .map(|r| build_self_telemetry_builder(r, config.batch));
    let worker_label = format!("core-{worker_id}");
    let mut reconnect_stop = stop.clone();

    loop {
        tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => {
                info!(worker_id, "worker received shutdown; closing active subscriptions and releasing block leases");
                break;
            }
            Some(arrival) = dialout_rx.recv() => {
                handle_dialout_arrival(
                    &config,
                    &leases,
                    &lease_mask,
                    &publisher,
                    &nats_client,
                    &counters,
                    &desired_by_key,
                    &key_by_device,
                    &mut active_targets,
                    arrival,
                )
                .await;
            }
            ev = async {
                match watcher.as_mut() {
                    Some(w) => w.next_event().await,
                    None => std::future::pending().await,
                }
            } => {
                match ev {
                    Some(DesiredEvent::Upsert { key, kv_revision, target }) => {
                        if worker_id == 0 {
                            dialout_index.upsert_rev(&key, kv_revision, &target);
                        }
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
                                &nats_client,
                                &counters,
                                &mut active_targets,
                                *target,
                            )
                            .await;
                        }
                    }
                    Some(DesiredEvent::Delete { key, kv_revision }) => {
                        if worker_id == 0 {
                            dialout_index.remove_by_key_rev(&key, kv_revision);
                        }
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
                    None => {
                        watcher = None;
                    }
                }
            }
            _ = desired_retry_tick.tick(), if watcher.is_none() => {
                if let Ok((w, snapshot)) =
                    DesiredWatcher::bind_with_snapshot(&js, &config.desired_bucket, &config.pool_id)
                        .await
                {
                    apply_desired_snapshot(
                        worker_id,
                        &config,
                        &leases,
                        &lease_mask,
                        &dialout_index,
                        &publisher,
                        &nats_client,
                        &counters,
                        &mut desired_by_key,
                        &mut key_by_device,
                        &mut active_targets,
                        snapshot,
                    )
                    .await;
                    watcher = Some(w);
                }
            }
            _ = reconcile_tick.tick() => {
                prune_finished_targets(&mut active_targets);

                let expired_first = leases.prune_expired(&lease_mask);
                if !expired_first.is_empty() {
                    stop_targets_for_blocks(&mut active_targets, &expired_first, TASK_STOP_TIMEOUT)
                        .await;
                }

                let kv_budget = config.lease_renew_interval.min(Duration::from_secs(5));
                let (acquired, mut lost) = match tokio::time::timeout(
                    kv_budget,
                    leases.reconcile(&js, &lease_mask),
                )
                .await
                {
                    Ok(res) => res,
                    Err(_) => {
                        warn!(worker_id, "lease reconcile timed out; pruning expired leases");
                        (Vec::new(), leases.prune_expired(&lease_mask))
                    }
                };
                match tokio::time::timeout(kv_budget, leases.renew_due(&lease_mask)).await {
                    Ok(renew_lost) => lost.extend(renew_lost),
                    Err(_) => {
                        warn!(worker_id, "lease renewal timed out; pruning expired leases");
                        lost.extend(leases.prune_expired(&lease_mask));
                    }
                }
                lost.extend(leases.prune_expired(&lease_mask));

                if !lost.is_empty() {
                    stop_targets_for_blocks(&mut active_targets, &lost, TASK_STOP_TIMEOUT).await;
                    leases.release_draining(&lease_mask).await;
                }
                if !acquired.is_empty() {
                    let acq_set: HashSet<u16> = acquired.into_iter().collect();
                    let to_start: Vec<DesiredTarget> = desired_by_key
                        .values()
                        .filter(|(_, t)| acq_set.contains(&t.block_id()))
                        .map(|(_, t)| t.clone())
                        .collect();
                    for t in to_start {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &lease_mask,
                            &publisher,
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
                    emit_self_telemetry(
                        route,
                        builder,
                        &publisher,
                        &config.metrics_stream,
                        &worker_label,
                        &snapshot,
                        &mut self_id_gen,
                        &mut self_buf,
                    )
                    .await;
                }
            }
            idle_res = publisher.drive_idle() => {
                if let Err(err) = idle_res {
                    warn!(worker_id, error = %err, "jetstream-push publisher disconnected; reconnecting");
                    stop_all_active_targets(&mut active_targets, Instant::now() + TASK_STOP_TIMEOUT)
                        .await;
                    let Some(new_pub) = connect_push_publisher(&nats_cfg, &mut reconnect_stop).await
                    else {
                        break;
                    };
                    let new_max_bytes = match effective_batch_max_bytes(
                        base_max_bytes,
                        &new_pub,
                        &config.metrics_stream,
                    ) {
                        Ok(v) => v,
                        Err(err) => {
                            error!(worker_id, error = %err, "invalid broker max_payload after reconnect");
                            return Err(err);
                        }
                    };
                    nats_client.events.replace_publisher(new_pub.clone());
                    publisher = new_pub;
                    config.batch.max_bytes = new_max_bytes;
                    self_builder = self_route
                        .as_ref()
                        .map(|r| build_self_telemetry_builder(r, config.batch));
                    let existing: Vec<DesiredTarget> =
                        desired_by_key.values().map(|(_, t)| t.clone()).collect();
                    for t in existing {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &lease_mask,
                            &publisher,
                            &nats_client,
                            &counters,
                            &mut active_targets,
                            t,
                        )
                        .await;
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
    events::drain(event_driver, deadline, "gNMI event acknowledgements").await
}

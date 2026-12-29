// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

pub(super) async fn redeem_grant_into_lease(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    grant: &CredentialGrantRef,
    nats: &WorkerNats,
) -> std::result::Result<CredentialLease, RedeemError> {
    if grant.grant_id.trim().is_empty() {
        return Err(RedeemError::Denied("empty credential grant_id".into()));
    }
    let req = RedeemCredentialRequest {
        component_id: &config.replica_id,
        grant_id: &grant.grant_id,
        device_uid: &desired.device_uid,
        endpoint: &desired.endpoint,
        pool_id: &config.pool_id,
    };
    let (cred, ttl) = redeem_credential(&nats.control, &req, Duration::from_secs(5)).await?;
    Ok(CredentialLease::from_validated(
        grant.grant_id.clone(),
        cred,
        Instant::now(),
        ttl,
    ))
}

pub(super) async fn wait_for_lease_expiry(lease_mask: &LeaseOwnershipMask, block_id: u16) {
    loop {
        let now = Instant::now();
        match lease_mask.deadline_at(block_id, now) {
            Some(dl) if dl.saturating_duration_since(now) > LEASE_EXPIRY_JITTER_GUARD => {
                tokio::time::sleep_until(dl.into()).await;
            }
            _ => return,
        }
    }
}

pub(super) enum GrantAcquireResult {
    Ready(CredentialGrantRef, Box<CredentialLease>),
    Stopped,
    RetryAfterBackoff,
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn require_and_redeem_grant(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    lease_mask: &LeaseOwnershipMask,
    block_id: u16,
    nats: &WorkerNats,
    grant_rx: &mut watch::Receiver<Option<CredentialGrantRef>>,
    cancel: &mut watch::Receiver<bool>,
) -> GrantAcquireResult {
    loop {
        if *cancel.borrow() || !lease_mask.holds(block_id) {
            return GrantAcquireResult::Stopped;
        }
        let current_grant = grant_rx.borrow_and_update().clone();
        let Some(grant) = current_grant.filter(|g| !g.grant_id.trim().is_empty()) else {
            warn!(device_uid = %desired.device_uid, "missing gNMI credential grant; refusing to subscribe");
            nats.events.emit(|out, id_gen| {
                build_lifecycle_gap_event_with_id_gen(
                    out,
                    id_gen,
                    &config.pool_id,
                    &config.replica_id,
                    &desired.device_uid,
                    Some(&desired.endpoint),
                    2,
                    4,
                    2,
                    "gNMI credential grant missing; refusing to subscribe",
                    "missing_credential_grant",
                    0,
                )
            });
            tokio::select! {
                biased;
                _ = cancel.wait_for(|&c| c) => return GrantAcquireResult::Stopped,
                () = wait_for_lease_expiry(lease_mask, block_id) => return GrantAcquireResult::Stopped,
                res = grant_rx.changed() => {
                    if res.is_err() {
                        return GrantAcquireResult::Stopped;
                    }
                    continue;
                }
            }
        };

        let redeem_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => return GrantAcquireResult::Stopped,
            () = wait_for_lease_expiry(lease_mask, block_id) => return GrantAcquireResult::Stopped,
            res = redeem_grant_into_lease(config, desired, &grant, nats) => res,
        };

        match redeem_res {
            Ok(lease) => return GrantAcquireResult::Ready(grant, Box::new(lease)),
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %err, "credential grant redemption failed");
                nats.events.emit(|out, id_gen| {
                    build_lifecycle_gap_event_with_id_gen(
                        out,
                        id_gen,
                        &config.pool_id,
                        &config.replica_id,
                        &desired.device_uid,
                        Some(&desired.endpoint),
                        2,
                        4,
                        2,
                        "gNMI credential grant redemption failed",
                        "credential_redeem_failed",
                        0,
                    )
                });
                return GrantAcquireResult::RetryAfterBackoff;
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_dialin_target_loop(
    config: DaemonConfig,
    desired: DesiredTarget,
    lease_mask: Arc<LeaseOwnershipMask>,
    publisher: Publisher,
    reconnect_gate: ReconnectGate,
    nats: WorkerNats,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let block_id = desired.block_id();
    let Ok(_) = Route::new(
        &desired.partition_id,
        &config.replica_id,
        &desired.device_uid,
    ) else {
        warn!(device_uid = %desired.device_uid, "invalid gNMI route");
        return;
    };
    let compiled = match desired.compile_profile(config.batch) {
        Ok(c) => c,
        Err(err) => {
            warn!(device_uid = %desired.device_uid, error = %err, "invalid gNMI target profile");
            return;
        }
    };

    let mut backoff = Duration::from_millis(250);
    let mut attempt = 0u64;

    loop {
        if *cancel.borrow() || !lease_mask.holds(block_id) {
            return;
        }
        let (current_grant, mut cred_lease) = match require_and_redeem_grant(
            &config,
            &desired,
            &lease_mask,
            block_id,
            &nats,
            &mut grant_rx,
            &mut cancel,
        )
        .await
        {
            GrantAcquireResult::Ready(g, l) => (g, *l),
            GrantAcquireResult::Stopped => return,
            GrantAcquireResult::RetryAfterBackoff => {
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {
                        backoff = Duration::from_millis(250);
                        continue;
                    }
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };

        let lookup_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => return,
            () = wait_for_lease_expiry(&lease_mask, block_id) => return,
            res = tokio::net::lookup_host(&desired.endpoint) => res,
        };
        let addr = match lookup_res {
            Ok(mut addrs) => match addrs.next() {
                Some(a) => a,
                None => {
                    warn!(device_uid = %desired.device_uid, endpoint = %desired.endpoint, "no address resolved");
                    tokio::select! {
                        biased;
                        _ = cancel.wait_for(|&c| c) => return,
                        () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                        _ = tokio::time::sleep(backoff) => {}
                    }
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                    continue;
                }
            },
            Err(err) => {
                warn!(device_uid = %desired.device_uid, endpoint = %desired.endpoint, error = %err, "DNS lookup failed");
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };

        let server_name = desired
            .server_name
            .as_deref()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                cred_lease
                    .cred
                    .tls_server_name
                    .as_deref()
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_else(|| {
                desired
                    .endpoint
                    .rsplit_once(':')
                    .map_or(desired.endpoint.as_str(), |(h, _)| h)
            });
        let ca_bytes = cred_lease
            .cred
            .ca_pem
            .as_deref()
            .map(str::as_bytes)
            .or_else(|| desired.effective_ca_pem().map(str::as_bytes));
        let roots = match load_root_store(ca_bytes, config.nats_ca_file.as_deref()) {
            Ok(r) => r,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %err, "missing trust roots");
                return;
            }
        };
        let client_id = cred_lease.cred.client_identity_pem();
        let auth = cred_lease.cred.grpc_auth();
        let route = Route::new(
            &desired.partition_id,
            &config.replica_id,
            &desired.device_uid,
        )
        .expect("already validated");

        let open_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => return,
            () = wait_for_lease_expiry(&lease_mask, block_id) => return,
            res = Subscription::open_with_profile(
                addr,
                server_name,
                roots,
                client_id,
                auth.as_ref(),
                route,
                compiled.clone(),
                desired.connect_timeout(),
                desired.setup_timeout(),
            ) => res,
        };

        let mut sub = match open_res {
            Ok(s) => s,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "gNMI connect/subscribe failed");
                counters.borrow_mut().reconnects += 1;
                nats.events.emit(|out, id_gen| {
                    build_lifecycle_gap_event_with_id_gen(
                        out,
                        id_gen,
                        &config.pool_id,
                        &config.replica_id,
                        &desired.device_uid,
                        Some(&desired.endpoint),
                        2,
                        3,
                        2,
                        "gNMI dial-in subscription setup failed",
                        "subscribe_setup_failed",
                        0,
                    )
                });
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = tokio::time::sleep(backoff + jitter) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };
        sub.set_lease_guard(Arc::clone(&lease_mask), block_id);
        sub.set_reconnect_gate(reconnect_gate.clone());
        let _active_guard = ActiveSessionGuard::acquire(&counters);
        let session_started = Instant::now();

        let outcome = drive_subscription_with_credentials(
            &config,
            &desired,
            &lease_mask,
            block_id,
            sub,
            &publisher,
            &nats,
            &counters,
            &mut cred_lease,
            current_grant,
            &mut grant_rx,
            &mut cancel,
        )
        .await;
        drop(_active_guard);
        drop(cred_lease);

        match outcome {
            SessionLoopOutcome::Cancelled | SessionLoopOutcome::LeaseExpired => return,
            SessionLoopOutcome::CredentialRevokedOrExpired => {
                nats.events.emit(|out, id_gen| {
                    build_lifecycle_gap_event_with_id_gen(
                        out,
                        id_gen,
                        &config.pool_id,
                        &config.replica_id,
                        &desired.device_uid,
                        Some(&desired.endpoint),
                        2,
                        4,
                        2,
                        "gNMI credential expired or revoked; session torn down",
                        "credential_expired_or_revoked",
                        0,
                    )
                });
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {}
                    _ = tokio::time::sleep(Duration::from_secs(2)) => {}
                }
            }
            SessionLoopOutcome::ReconnectRequested => {
                counters.borrow_mut().reconnects += 1;
                if session_started.elapsed() >= Duration::from_secs(30) {
                    backoff = Duration::from_millis(250);
                }
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = tokio::time::sleep(backoff + jitter) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
        }
    }
}

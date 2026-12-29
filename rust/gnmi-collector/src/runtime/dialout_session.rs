// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

struct TunnelCloseGuard {
    tx: watch::Sender<bool>,
    armed: bool,
}

impl TunnelCloseGuard {
    fn new(tx: watch::Sender<bool>) -> Self {
        Self { tx, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TunnelCloseGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = self.tx.send(true);
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_dialout_session(
    config: DaemonConfig,
    desired: DesiredTarget,
    authenticated_peer_identity: String,
    lease_mask: Arc<LeaseOwnershipMask>,
    channel: tonic::transport::Channel,
    tunnel_cancel: watch::Sender<bool>,
    publisher: Publisher,
    reconnect_gate: ReconnectGate,
    nats: WorkerNats,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let tunnel_cancel_check = tunnel_cancel.clone();
    let mut close_guard = TunnelCloseGuard::new(tunnel_cancel);
    if desired.dialout_peer_identity() != authenticated_peer_identity
        || *tunnel_cancel_check.borrow()
    {
        return;
    }
    let block_id = desired.block_id();
    if Route::new(
        &desired.partition_id,
        &config.replica_id,
        &desired.device_uid,
    )
    .is_err()
    {
        return;
    }
    let Ok(compiled) = desired.compile_profile(config.batch) else {
        return;
    };

    let mut backoff = Duration::from_millis(250);
    let mut attempt = 0u64;

    loop {
        if *tunnel_cancel_check.borrow() {
            return;
        }
        if *cancel.borrow() {
            if !*tunnel_cancel_check.borrow() {
                close_guard.disarm();
            }
            return;
        }
        if !lease_mask.holds(block_id) {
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
            GrantAcquireResult::Stopped => {
                if *cancel.borrow() && !*tunnel_cancel_check.borrow() {
                    close_guard.disarm();
                }
                return;
            }
            GrantAcquireResult::RetryAfterBackoff => {
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        if !*tunnel_cancel_check.borrow() {
                            close_guard.disarm();
                        }
                        return;
                    }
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

        if desired.dialout_peer_identity() != authenticated_peer_identity
            || *tunnel_cancel_check.borrow()
        {
            return;
        }
        let auth = cred_lease.cred.grpc_auth();
        let route = Route::new(
            &desired.partition_id,
            &config.replica_id,
            &desired.device_uid,
        )
        .expect("already validated");
        let open_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => {
                if !*tunnel_cancel_check.borrow() {
                    close_guard.disarm();
                }
                return;
            }
            () = wait_for_lease_expiry(&lease_mask, block_id) => return,
            res = Subscription::open_on_channel(
                channel.clone(),
                auth.as_ref(),
                route,
                compiled.clone(),
                desired.setup_timeout(),
            ) => res,
        };

        let mut sub = match open_res {
            Ok(s) => s,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "dial-out reverse Subscribe failed; closing tunnel for replacement registration");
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
                        "gNMI dial-out reverse Subscribe failed",
                        "dialout_subscribe_failed",
                        0,
                    )
                });
                return;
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
            SessionLoopOutcome::ReconnectRequested => {
                counters.borrow_mut().reconnects += 1;
                if session_started.elapsed() >= Duration::from_secs(30) {
                    backoff = Duration::from_millis(250);
                }
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        if !*tunnel_cancel_check.borrow() {
                            close_guard.disarm();
                        }
                        return;
                    }
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {
                        backoff = Duration::from_millis(250);
                    }
                    _ = tokio::time::sleep(backoff + jitter) => {
                        backoff = (backoff * 2).min(Duration::from_secs(30));
                    }
                }
            }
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
                        "gNMI dial-out credential expired or revoked; closing tunnel",
                        "credential_expired_or_revoked",
                        0,
                    )
                });
                return;
            }
            SessionLoopOutcome::Cancelled => {
                if !*tunnel_cancel_check.borrow() {
                    close_guard.disarm();
                }
                return;
            }
            SessionLoopOutcome::LeaseExpired => return,
        }
    }
}

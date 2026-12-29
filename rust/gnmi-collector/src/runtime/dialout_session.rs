// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

struct TunnelCloseGuard(watch::Sender<bool>);
impl Drop for TunnelCloseGuard {
    fn drop(&mut self) {
        let _ = self.0.send(true);
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_dialout_session(
    config: DaemonConfig,
    desired: DesiredTarget,
    lease_mask: Arc<LeaseOwnershipMask>,
    channel: tonic::transport::Channel,
    tunnel_cancel: watch::Sender<bool>,
    publisher: Publisher,
    nats: WorkerNats,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let _close_on_exit = TunnelCloseGuard(tunnel_cancel);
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
            GrantAcquireResult::Stopped | GrantAcquireResult::RetryAfterBackoff => return,
        };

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
                nats.events.emit(|out| {
                    build_lifecycle_gap_event(
                        out,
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
        let _active_guard = ActiveSessionGuard::acquire(&counters);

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
                continue;
            }
            SessionLoopOutcome::CredentialRevokedOrExpired => {
                nats.events.emit(|out| {
                    build_lifecycle_gap_event(
                        out,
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
            SessionLoopOutcome::Cancelled | SessionLoopOutcome::LeaseExpired => return,
        }
    }
}

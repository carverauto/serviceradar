// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

pub(super) enum SessionLoopOutcome {
    Cancelled,
    LeaseExpired,
    CredentialRevokedOrExpired,
    ReconnectRequested,
}

enum InnerStepAction {
    Close(SessionLoopOutcome),
    Stepped(Result<Event>),
}

fn sync_counters_and_drop_delta(
    sub: &Subscription,
    counters: &Rc<RefCell<WorkerCounters>>,
    prev_dropped: &mut u64,
    prev_gaps: &mut u64,
) -> usize {
    let st = sub.stats();
    let dropped_delta = st.dropped_points.saturating_sub(*prev_dropped);
    let gaps_delta = st.gap_events.saturating_sub(*prev_gaps);
    {
        let mut c = counters.borrow_mut();
        c.dropped_points = c.dropped_points.saturating_add(dropped_delta);
        c.gap_events = c.gap_events.saturating_add(gaps_delta);
        if st.last_puback_latency_ns > 0 {
            c.last_puback_latency_ns = st.last_puback_latency_ns;
        }
    }
    *prev_dropped = st.dropped_points;
    *prev_gaps = st.gap_events;
    usize::try_from(dropped_delta).unwrap_or(usize::MAX)
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn drive_subscription_with_credentials(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    lease_mask: &LeaseOwnershipMask,
    block_id: u16,
    mut sub: Subscription,
    publisher: &Publisher,
    nats: &WorkerNats,
    counters: &Rc<RefCell<WorkerCounters>>,
    cred_lease: &mut CredentialLease,
    mut active_grant: CredentialGrantRef,
    grant_rx: &mut watch::Receiver<Option<CredentialGrantRef>>,
    cancel: &mut watch::Receiver<bool>,
) -> SessionLoopOutcome {
    let mut prev_dropped = 0u64;
    let mut prev_gaps = 0u64;
    let mut next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);

    loop {
        let now = Instant::now();
        if !lease_mask.holds(block_id) {
            sub.close(publisher);
            let unconfirmed =
                sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
            if unconfirmed > 0 {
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
                        "gNMI lease expired with unconfirmed batches",
                        "lease_expired_unconfirmed",
                        unconfirmed,
                    )
                });
            }
            return SessionLoopOutcome::LeaseExpired;
        }
        if cred_lease.is_expired(now) {
            sub.close(publisher);
            let _ = sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
            return SessionLoopOutcome::CredentialRevokedOrExpired;
        }

        let action = {
            let step_fut = sub.step(publisher, &config.metrics_stream);
            tokio::pin!(step_fut);

            let cred_sleep = tokio::time::sleep_until(next_cred_check.into());
            tokio::pin!(cred_sleep);
            let mut inner_cancel = cancel.clone();

            loop {
                let lease_dl = match lease_mask.deadline(block_id) {
                    Some(dl) => dl,
                    None => break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired),
                };
                let lease_sleep = tokio::time::sleep_until(lease_dl.into());
                tokio::pin!(lease_sleep);

                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                    }
                    _ = &mut lease_sleep => {
                        if !lease_mask.holds(block_id) {
                            break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired);
                        }
                    }
                    res = grant_rx.changed() => {
                        if res.is_err() {
                            break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                        }
                        let next_grant = grant_rx.borrow_and_update().clone();
                        match next_grant {
                            Some(new_grant) if new_grant == active_grant => {}
                            Some(new_grant) => {
                                let old_fp = cred_lease.fingerprint;
                                let redeem_res = tokio::select! {
                                    biased;
                                    _ = inner_cancel.wait_for(|&c| c) => {
                                        break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                                    }
                                    () = wait_for_lease_expiry(lease_mask, block_id) => {
                                        break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired);
                                    }
                                    r = redeem_grant_into_lease(config, desired, &new_grant, nats) => r,
                                };
                                match redeem_res {
                                    Ok(new_lease) => {
                                        let changed = old_fp != new_lease.fingerprint;
                                        active_grant = new_grant;
                                        *cred_lease = new_lease;
                                        next_cred_check =
                                            cred_lease.renew_at.min(cred_lease.expires_at);
                                        cred_sleep.as_mut().reset(next_cred_check.into());
                                        if changed {
                                            info!(device_uid = %desired.device_uid, "gNMI KV credential rotated; replacing session");
                                            break InnerStepAction::Close(
                                                SessionLoopOutcome::ReconnectRequested,
                                            );
                                        }
                                    }
                                    Err(RedeemError::Denied(reason)) => {
                                        warn!(device_uid = %desired.device_uid, reason = %reason, "KV grant re-redemption denied; tearing down session");
                                        break InnerStepAction::Close(
                                            SessionLoopOutcome::CredentialRevokedOrExpired,
                                        );
                                    }
                                    Err(RedeemError::Transport(err)) => {
                                        warn!(device_uid = %desired.device_uid, error = %err, "KV grant re-redemption transport error");
                                        active_grant = new_grant;
                                        if cred_lease.is_expired(Instant::now()) {
                                            break InnerStepAction::Close(
                                                SessionLoopOutcome::CredentialRevokedOrExpired,
                                            );
                                        }
                                        next_cred_check = (Instant::now()
                                            + CREDENTIAL_RETRY_INTERVAL)
                                            .min(cred_lease.expires_at);
                                        cred_sleep.as_mut().reset(next_cred_check.into());
                                    }
                                }
                            }
                            None => {
                                break InnerStepAction::Close(
                                    SessionLoopOutcome::CredentialRevokedOrExpired,
                                );
                            }
                        }
                    }
                    _ = &mut cred_sleep => {
                        let now = Instant::now();
                        if cred_lease.is_expired(now) {
                            break InnerStepAction::Close(
                                SessionLoopOutcome::CredentialRevokedOrExpired,
                            );
                        }
                        if cred_lease.needs_renewal(now) {
                            let old_fp = cred_lease.fingerprint;
                            let redeem_res = tokio::select! {
                                biased;
                                _ = inner_cancel.wait_for(|&c| c) => {
                                    break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                                }
                                () = wait_for_lease_expiry(lease_mask, block_id) => {
                                    break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired);
                                }
                                r = redeem_grant_into_lease(config, desired, &active_grant, nats) => r,
                            };
                            match redeem_res {
                                Ok(new_lease) => {
                                    let changed = old_fp != new_lease.fingerprint;
                                    *cred_lease = new_lease;
                                    next_cred_check =
                                        cred_lease.renew_at.min(cred_lease.expires_at);
                                    cred_sleep.as_mut().reset(next_cred_check.into());
                                    if changed {
                                        info!(device_uid = %desired.device_uid, "gNMI credential rotated; replacing session");
                                        break InnerStepAction::Close(
                                            SessionLoopOutcome::ReconnectRequested,
                                        );
                                    }
                                }
                                Err(RedeemError::Denied(reason)) => {
                                    warn!(device_uid = %desired.device_uid, reason = %reason, "proactive credential renewal denied; tearing down session immediately");
                                    break InnerStepAction::Close(
                                        SessionLoopOutcome::CredentialRevokedOrExpired,
                                    );
                                }
                                Err(RedeemError::Transport(err)) => {
                                    warn!(device_uid = %desired.device_uid, error = %err, "proactive credential renewal transport error");
                                    if cred_lease.is_expired(Instant::now()) {
                                        break InnerStepAction::Close(
                                            SessionLoopOutcome::CredentialRevokedOrExpired,
                                        );
                                    }
                                    next_cred_check = (Instant::now() + CREDENTIAL_RETRY_INTERVAL)
                                        .min(cred_lease.expires_at);
                                    cred_sleep.as_mut().reset(next_cred_check.into());
                                }
                            }
                        } else {
                            next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);
                            cred_sleep.as_mut().reset(next_cred_check.into());
                        }
                    }
                    step_res = &mut step_fut => {
                        break InnerStepAction::Stepped(step_res);
                    }
                }
            }
        };

        match action {
            InnerStepAction::Close(outcome) => {
                sub.close(publisher);
                let unconfirmed =
                    sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
                if unconfirmed > 0 {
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
                            "gNMI session closed with unconfirmed batches",
                            "unconfirmed_batches_on_close",
                            unconfirmed,
                        )
                    });
                }
                return outcome;
            }
            InnerStepAction::Stepped(step_res) => {
                let newly_dropped =
                    sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);

                match step_res {
                    Ok(Event::Synchronized) => {
                        nats.events.emit(|out| {
                            build_lifecycle_gap_event(
                                out,
                                &config.pool_id,
                                &config.replica_id,
                                &desired.device_uid,
                                Some(&desired.endpoint),
                                1,
                                1,
                                1,
                                "gNMI subscription synchronized",
                                "synchronized",
                                0,
                            )
                        });
                    }
                    Ok(Event::Stored { .. }) => {}
                    Ok(Event::Gap {
                        dropped_points,
                        reason,
                    }) => {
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
                                "gNMI subscription gap detected",
                                reason,
                                dropped_points,
                            )
                        });
                    }
                    Ok(Event::NotificationEvent {
                        kind,
                        timestamp_ns,
                        value,
                        attrs,
                        attr_len,
                    }) => {
                        nats.events.emit(|out| {
                            build_notification_ocsf_event(
                                out,
                                &config.pool_id,
                                &config.replica_id,
                                &desired.device_uid,
                                Some(&desired.endpoint),
                                kind,
                                timestamp_ns,
                                &value,
                                &attrs[..attr_len as usize],
                            )
                        });
                    }
                    Err(err) => {
                        sub.close(publisher);
                        let extra_dropped = sync_counters_and_drop_delta(
                            &sub,
                            counters,
                            &mut prev_dropped,
                            &mut prev_gaps,
                        );
                        let total_unconfirmed = newly_dropped.saturating_add(extra_dropped);
                        if total_unconfirmed == 0 {
                            counters.borrow_mut().gap_events += 1;
                        }
                        if !lease_mask.holds(block_id) {
                            warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "gNMI session stopped on block lease expiry");
                            return SessionLoopOutcome::LeaseExpired;
                        }
                        warn!(device_uid = %desired.device_uid, unconfirmed_points = total_unconfirmed, error = %format!("{err:#}"), "gNMI session error; marking gap and reconnecting");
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
                                "gNMI stream disconnected",
                                "stream_error",
                                total_unconfirmed,
                            )
                        });
                        return SessionLoopOutcome::ReconnectRequested;
                    }
                }
            }
        }
    }
}

// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

pub(super) enum SessionLoopOutcome {
    Cancelled,
    LeaseExpired,
    CredentialRevokedOrExpired,
    ReconnectRequested,
}

#[allow(clippy::large_enum_variant)]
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

    // Hoist timers and any in-flight credential redemption outside the per-batch loop
    // so step_fut keeps driving Publisher::io_owner uninterrupted during renewal/rotation.
    type RedeemFuture<'a> = std::pin::Pin<
        Box<
            dyn std::future::Future<Output = std::result::Result<CredentialLease, RedeemError>>
                + 'a,
        >,
    >;
    struct InFlightRedeem<'a> {
        grant: CredentialGrantRef,
        is_rotation: bool,
        old_fp: [u8; 32],
        fut: RedeemFuture<'a>,
    }

    let cred_sleep = tokio::time::sleep_until(next_cred_check.into());
    tokio::pin!(cred_sleep);
    let mut cred_armed_at: Option<Instant> = Some(next_cred_check);
    let lease_sleep = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(lease_sleep);
    let mut lease_armed_at: Option<Instant> = None;
    let mut in_flight_redeem: Option<InFlightRedeem<'_>> = None;

    loop {
        let now = Instant::now();
        let Some(lease_dl) = lease_mask.deadline_at(block_id, now) else {
            sub.close(publisher);
            let unconfirmed =
                sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
            if unconfirmed > 0 {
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
                        "gNMI lease expired with unconfirmed batches",
                        "lease_expired_unconfirmed",
                        unconfirmed,
                    )
                });
            }
            return SessionLoopOutcome::LeaseExpired;
        };
        if cred_lease.is_expired(now) {
            sub.close(publisher);
            let _ = sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
            return SessionLoopOutcome::CredentialRevokedOrExpired;
        }
        sync_sleep(lease_sleep.as_mut(), &mut lease_armed_at, Some(lease_dl));
        sync_sleep(
            cred_sleep.as_mut(),
            &mut cred_armed_at,
            Some(if in_flight_redeem.is_some() {
                cred_lease.expires_at
            } else {
                next_cred_check
            }),
        );

        let action = {
            let step_fut = sub.step_managed(publisher, &config.metrics_stream);
            tokio::pin!(step_fut);

            loop {
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                    }
                    _ = lease_sleep.as_mut(), if lease_armed_at.is_some() => {
                        lease_armed_at = None;
                        let check_now = Instant::now();
                        match lease_mask.deadline_at(block_id, check_now) {
                            None => break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired),
                            Some(dl)
                                if dl.saturating_duration_since(check_now)
                                    <= LEASE_EXPIRY_JITTER_GUARD =>
                            {
                                break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired);
                            }
                            Some(dl) => {
                                sync_sleep(lease_sleep.as_mut(), &mut lease_armed_at, Some(dl));
                            }
                        }
                    }
                    res = grant_rx.changed() => {
                        if res.is_err() {
                            break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                        }
                        let next_grant = grant_rx.borrow_and_update().clone();
                        match next_grant {
                            Some(new_grant) if new_grant == active_grant => {
                                if in_flight_redeem.as_ref().is_some_and(|r| r.is_rotation) {
                                    in_flight_redeem = None;
                                    next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);
                                    sync_sleep(
                                        cred_sleep.as_mut(),
                                        &mut cred_armed_at,
                                        Some(next_cred_check),
                                    );
                                }
                            }
                            Some(new_grant) => {
                                let old_fp = cred_lease.fingerprint;
                                let grant_for_fut = new_grant.clone();
                                in_flight_redeem = Some(InFlightRedeem {
                                    grant: new_grant,
                                    is_rotation: true,
                                    old_fp,
                                    fut: Box::pin(async move {
                                        redeem_grant_into_lease(
                                            config,
                                            desired,
                                            &grant_for_fut,
                                            nats,
                                        )
                                        .await
                                    }),
                                });
                                sync_sleep(
                                    cred_sleep.as_mut(),
                                    &mut cred_armed_at,
                                    Some(cred_lease.expires_at),
                                );
                            }
                            None => {
                                break InnerStepAction::Close(
                                    SessionLoopOutcome::CredentialRevokedOrExpired,
                                );
                            }
                        }
                    }
                    redeem_res = async {
                        in_flight_redeem
                            .as_mut()
                            .expect("guarded by is_some")
                            .fut
                            .as_mut()
                            .await
                    }, if in_flight_redeem.is_some() => {
                        let finished = in_flight_redeem.take().expect("checked present");
                        match redeem_res {
                            Ok(new_lease) => {
                                let changed = finished.old_fp != new_lease.fingerprint;
                                if finished.is_rotation {
                                    active_grant = finished.grant;
                                }
                                *cred_lease = new_lease;
                                next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);
                                sync_sleep(
                                    cred_sleep.as_mut(),
                                    &mut cred_armed_at,
                                    Some(next_cred_check),
                                );
                                if changed {
                                    info!(device_uid = %desired.device_uid, "gNMI credential rotated; replacing session");
                                    break InnerStepAction::Close(
                                        SessionLoopOutcome::ReconnectRequested,
                                    );
                                }
                            }
                            Err(RedeemError::Denied(reason)) => {
                                warn!(device_uid = %desired.device_uid, reason = %reason, "credential redemption denied; tearing down session immediately");
                                break InnerStepAction::Close(
                                    SessionLoopOutcome::CredentialRevokedOrExpired,
                                );
                            }
                            Err(RedeemError::Transport(err)) => {
                                warn!(device_uid = %desired.device_uid, error = %err, "credential redemption transport error");
                                if finished.is_rotation {
                                    active_grant = finished.grant;
                                }
                                let retry_now = Instant::now();
                                if cred_lease.is_expired(retry_now) {
                                    break InnerStepAction::Close(
                                        SessionLoopOutcome::CredentialRevokedOrExpired,
                                    );
                                }
                                next_cred_check = (retry_now + CREDENTIAL_RETRY_INTERVAL)
                                    .min(cred_lease.expires_at);
                                sync_sleep(
                                    cred_sleep.as_mut(),
                                    &mut cred_armed_at,
                                    Some(next_cred_check),
                                );
                            }
                        }
                    }
                    _ = cred_sleep.as_mut(), if cred_armed_at.is_some() => {
                        cred_armed_at = None;
                        let now = Instant::now();
                        if cred_lease.is_expired(now) {
                            break InnerStepAction::Close(
                                SessionLoopOutcome::CredentialRevokedOrExpired,
                            );
                        }
                        if in_flight_redeem.is_none()
                            && (cred_lease.needs_renewal(now)
                                || cred_lease.grant_id != active_grant.grant_id)
                        {
                            let old_fp = cred_lease.fingerprint;
                            let grant_for_fut = active_grant.clone();
                            in_flight_redeem = Some(InFlightRedeem {
                                grant: active_grant.clone(),
                                is_rotation: false,
                                old_fp,
                                fut: Box::pin(async move {
                                    redeem_grant_into_lease(config, desired, &grant_for_fut, nats)
                                        .await
                                }),
                            });
                            sync_sleep(
                                cred_sleep.as_mut(),
                                &mut cred_armed_at,
                                Some(cred_lease.expires_at),
                            );
                        } else {
                            let target_dl = if in_flight_redeem.is_some() {
                                cred_lease.expires_at
                            } else {
                                cred_lease
                                    .renew_at
                                    .min(cred_lease.expires_at)
                                    .max(now + LEASE_EXPIRY_JITTER_GUARD)
                            };
                            next_cred_check = target_dl;
                            sync_sleep(
                                cred_sleep.as_mut(),
                                &mut cred_armed_at,
                                Some(next_cred_check),
                            );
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
                        nats.events.emit(|out, id_gen| {
                            build_lifecycle_gap_event_with_id_gen(
                                out,
                                id_gen,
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
                        nats.events.emit(|out, id_gen| {
                            notification_from_attrs(
                                out,
                                id_gen,
                                &config.pool_id,
                                &config.replica_id,
                                &desired.device_uid,
                                Some(&desired.endpoint),
                                kind,
                                timestamp_ns,
                                value.as_str(),
                                attrs[..usize::from(attr_len)]
                                    .iter()
                                    .map(|(key, val)| (*key, val.as_str())),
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

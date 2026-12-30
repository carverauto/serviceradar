// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Binding to core-reconciled durables, long-poll pulls, and the shutdown hand-back.

mod budget;
#[cfg(test)]
mod tests;

use std::time::{Duration, Instant};

use jetstream_pull::{BindOnlyConsumer, PullConfig, PullError, PullSettlementReason};
use tracing::{debug, info, warn};

pub(super) use self::budget::{BindingState, build_bindings};
use self::budget::{
    PullBudgetUsage, binding_is_eligible, busy_pull_caps, idle_pull_caps, pull_grant_for_binding,
};
use super::{CoreWorker, Io};

use futures::FutureExt;
use std::task::Poll;

const POLL_TURN: Duration = Duration::from_millis(20);
const MAX_MESSAGES_PER_TURN: usize = 64;
const REBIND_INITIAL: Duration = Duration::from_millis(250);

fn poll_ready<T, U>(
    health: &crate::worker::HealthProbeState,
    items: &mut [T],
    start: usize,
    mut poll: impl FnMut(&mut T) -> Poll<U>,
) -> Poll<(usize, U)> {
    if !health.is_ready() {
        return Poll::Pending;
    }
    for offset in 0..items.len() {
        let idx = (start + offset) % items.len();
        if let Poll::Ready(item) = poll(&mut items[idx]) {
            return Poll::Ready((idx, item));
        }
    }
    Poll::Pending
}

impl CoreWorker {
    pub(super) async fn wait_for_delivery(&mut self, io: &mut Io, wait: Duration) {
        let mut shutdown = self.shutdown_rx.clone();
        let start = self.next_poll_binding;
        let saturated = self.pending_pubs.is_saturated();
        let deadline = Instant::now() + wait;
        let ready = std::future::poll_fn(|cx| {
            poll_ready(&self.health, &mut self.bindings, start, |state| {
                if Instant::now() >= deadline
                    || state
                        .lease_block_id
                        .is_some_and(|id| !self.leases.holds_block(id))
                {
                    return Poll::Pending;
                }
                let Some(session) = state.session.as_mut() else {
                    return Poll::Pending;
                };
                if saturated || !session.capacity().has_active_pull() {
                    return Poll::Pending;
                }
                let polled = {
                    let next = std::pin::pin!(session.next_with_external_timer());
                    next.poll(cx)
                };
                match polled {
                    Poll::Ready(Ok(Some(msg))) => Poll::Ready(Ok(Some(msg))),
                    Poll::Ready(Err(err)) => Poll::Ready(Err(err)),
                    Poll::Ready(Ok(None)) if !session.capacity().has_active_pull() => {
                        state.observe_idle();
                        Poll::Ready(Ok(None))
                    }
                    Poll::Ready(Ok(None)) => Poll::Pending,
                    Poll::Pending => Poll::Pending,
                }
            })
        });
        tokio::select! {
            biased;
            _ = shutdown.wait_for(|s| *s) => {}
            _ = tokio::time::sleep(wait) => {}
            (idx, result) = tokio::task::unconstrained(ready) => match result {
                Ok(None) => {}
                Ok(Some(msg)) => {
                    self.bindings[idx].observe_delivery(msg.pending, Instant::now());
                    self.ingest(io, idx, msg).await;
                    self.bindings[idx].sync_recovery_state();
                }
                Err(err) => {
                    warn!(error = %err, "pull stream failed; rebinding");
                    self.bindings[idx].drain_before_rebind();
                }
            }
        }
    }

    pub(super) fn pull_config(&self, immediate_retry: bool) -> PullConfig {
        let s = &self.config.initial_settings;
        let mut cfg = PullConfig {
            immediate_retry,
            max_messages: self.max_in_flight_messages,
            max_bytes: self.max_in_flight_bytes,
            ..PullConfig::default()
        };
        if s.pull_expires_ms > 0 {
            cfg.expires = Duration::from_millis(s.pull_expires_ms);
        }
        if s.progress_interval_ms > 0 {
            cfg.in_progress_interval = Duration::from_millis(s.progress_interval_ms);
        }
        let snap = self.snapshots.settings.load();
        let mut wait = s.ack_wait_ms;
        if let Some(entry) = &snap {
            let live = &entry.value;
            if let Some(ms) = live.pull_expires_ms {
                cfg.expires = Duration::from_millis(ms.max(1));
            }
            if let Some(ms) = live.progress_interval_ms {
                cfg.in_progress_interval = Duration::from_millis(ms.max(1));
            }
            wait = live.ack_wait_ms.unwrap_or(wait);
        }
        if wait > 0 {
            cfg.in_progress_interval = cfg
                .in_progress_interval
                .min(Duration::from_millis((wait / 2).max(1)));
        }
        cfg
    }

    pub(super) fn has_eligible_ordered_binding(&self) -> bool {
        let cutover_open = self.cutover_gate.is_open();
        self.bindings.iter().any(|b| {
            b.binding.block_leased
                && b.lease_block_id.is_some()
                && (!b.binding.dataset.is_alert_feeding() || cutover_open)
        })
    }

    fn worker_pull_budget_usage(&mut self) -> PullBudgetUsage {
        for binding in &mut self.bindings {
            binding.held_usage = (0, 0);
        }
        for (&(bi, _), source) in &self.held {
            let held = &mut self.bindings[bi].held_usage;
            held.0 += 1;
            held.1 += source.message.length;
        }
        let mut usage = PullBudgetUsage::default();
        for binding in &self.bindings {
            let draining = binding
                .lease_block_id
                .is_some_and(|id| self.leases.draining(id));
            usage.replace(Default::default(), binding.usage(draining));
        }
        usage
    }

    /// Binds every eligible durable before readiness or pulling begins.
    ///
    /// - Unordered bindings must all be bound for readiness.
    /// - Ordered bindings are required only for blocks whose KV lease this
    ///   worker currently holds; unheld blocks are skipped (and unbound if
    ///   previously held) so another replica owning a block never stalls this one.
    pub(super) async fn bind_eligible(&mut self, io: &mut Io) -> bool {
        let now = Instant::now();
        let cutover_open = self.cutover_gate.is_open();
        let mut all_bound = true;
        let mut attempts = 0;
        for bi in 0..self.bindings.len() {
            if self.shutting_down() {
                return false;
            }
            let holds_block = self.bindings[bi]
                .lease_block_id
                .is_some_and(|id| self.leases.holds_block(id));
            if !binding_is_eligible(&self.bindings[bi], cutover_open, holds_block) {
                if self.bindings[bi].session.is_some() {
                    self.bindings[bi].unbind(now);
                }
                continue;
            }
            if self.bindings[bi].session.is_some() {
                continue;
            }
            if Instant::now() < self.bindings[bi].next_bind_at {
                all_bound = false;
                continue;
            }
            if attempts >= 64 || now.elapsed() >= Duration::from_millis(250) {
                return false;
            }
            attempts += 1;
            let wait = self
                .leases
                .remaining()
                .unwrap_or(Duration::from_secs(5))
                .min(Duration::from_secs(5));
            if self.leases.maintenance_wait().is_zero() {
                return false;
            }
            if !matches!(
                tokio::time::timeout(wait, self.try_bind(io, bi, Instant::now() + wait)).await,
                Ok(true)
            ) {
                all_bound = false;
            }
        }
        let mut lag = self.metrics.consumer_lag.lock().unwrap();
        for binding in &self.bindings {
            if binding.session.is_some() && binding.consumer.is_some() {
                if let Some(value) = lag.get_mut(&binding.durable) {
                    *value = binding.pending;
                } else {
                    lag.insert(binding.durable.clone(), binding.pending);
                }
            } else {
                lag.remove(&binding.durable);
            }
        }
        all_bound
    }

    /// Pulls and ingests from already-bound eligible bindings in round-robin
    /// order while respecting the worker-wide in-flight message and byte budget.
    pub(super) async fn poll_bindings(&mut self, io: &mut Io) -> bool {
        if self.bindings.is_empty() || self.pending_pubs.is_saturated() {
            return false;
        }
        let cutover_open = self.cutover_gate.is_open();
        let len = self.bindings.len();
        let start = self.next_poll_binding % len;
        let mut any = false;
        let mut usage = self.worker_pull_budget_usage();
        let turn = Instant::now();
        let budget = self.leases.remaining().unwrap_or(POLL_TURN).min(POLL_TURN);
        for offset in 0..len {
            if self.shutting_down()
                || !self.health.is_ready()
                || self.pending_pubs.is_saturated()
                || turn.elapsed() >= budget
            {
                break;
            }
            let bi = (start + offset) % len;
            let holds_block = self.bindings[bi]
                .lease_block_id
                .is_some_and(|id| self.leases.holds_block(id));
            if self.bindings[bi].session.is_none() {
                continue;
            }
            let draining = self.bindings[bi]
                .lease_block_id
                .is_some_and(|id| self.leases.draining(id));
            usage.replace(self.bindings[bi].usage(draining), Default::default());
            if binding_is_eligible(&self.bindings[bi], cutover_open, holds_block) {
                any |= self.pull_and_ingest(io, bi, usage, turn + budget).await;
            } else {
                self.bindings[bi].unbind(Instant::now());
            }
            usage.replace(Default::default(), self.bindings[bi].usage(draining));
            if turn.elapsed() >= budget {
                self.next_poll_binding = (bi + 1) % len;
                return any;
            }
        }
        self.next_poll_binding = (start + 1) % len;
        any
    }

    async fn try_bind(&mut self, io: &mut Io, bi: usize, deadline: Instant) -> bool {
        let now = Instant::now();
        let binding = self.bindings[bi].binding;
        let ordered_single_worker = if binding.block_leased {
            let Some(block_id) = self.bindings[bi].lease_block_id else {
                self.bindings[bi].unbind(now);
                return false;
            };
            // Design D4: never bind or pull an ordered durable without holding its KV lease.
            if !self.leases.holds_block(block_id) {
                self.bindings[bi].unbind(now);
                return false;
            }
            true
        } else {
            false
        };

        if self.bindings[bi].consumer.is_none() {
            let cfg = self.pull_config(binding.immediate_retry);
            match BindOnlyConsumer::new(
                io.js.clone(),
                binding.stream,
                self.bindings[bi].durable.clone(),
                cfg,
            ) {
                Ok(c) => self.bindings[bi].consumer = Some(c),
                Err(err) => {
                    warn!(consumer = %self.bindings[bi].durable, error = %err, "invalid pull config");
                    self.bindings[bi].unbind(now);
                    return false;
                }
            }
        }
        let mut consumer = self.bindings[bi]
            .consumer
            .take()
            .expect("consumer set above");
        let result =
            super::acks::with_progress(&mut self.bindings, deadline, consumer.try_bind_once())
                .await;
        let state = &mut self.bindings[bi];
        let consumer = state.consumer.insert(consumer);
        let bound = match result {
            Ok(true) => consumer.start_session(ordered_single_worker),
            Ok(false) => {
                debug!(stream = binding.stream, consumer = %state.durable, "durable not yet created");
                state.unbind(now);
                return false;
            }
            Err(err) => Err(err),
        };
        match bound {
            Ok(mut session) => {
                if let Some(id) = state.lease_block_id {
                    if !self.leases.holds_block(id) {
                        state.unbind(now);
                        return false;
                    }
                    let lease = &self.leases.held[&id];
                    state.apply_lease_recovery(&mut session, lease);
                }
                info!(
                    stream = binding.stream,
                    consumer = %state.durable,
                    ordered_single_worker,
                    block_id = ?state.lease_block_id,
                    "bound durable"
                );
                state.pending = (Instant::now(), session.consumer_info().num_pending);
                state.session = Some(session);
                state.bind_backoff = REBIND_INITIAL;
                true
            }
            Err(err) => {
                warn!(stream = binding.stream, consumer = %state.durable, error = %err, "bind failed; retrying");
                state.unbind(now);
                false
            }
        }
    }

    /// Returns `true` when at least one message was processed.
    async fn pull_and_ingest(
        &mut self,
        io: &mut Io,
        bi: usize,
        others: PullBudgetUsage,
        deadline: Instant,
    ) -> bool {
        let mut processed = 0usize;
        let max_msgs = self.max_in_flight_messages;
        let max_bytes = self.max_in_flight_bytes;
        loop {
            if Instant::now() >= deadline
                || !self.health.is_ready()
                || self.pending_pubs.is_saturated()
            {
                return processed > 0;
            }
            let Some(session) = self.bindings[bi].session.as_mut() else {
                return processed > 0;
            };
            if !session.capacity().has_active_pull() && session.buffered_usage().0 == 0 {
                session.drain_ready();
            }
            let Some(session) = self.bindings[bi].session.as_ref() else {
                return processed > 0;
            };
            if !session.capacity().has_active_pull() && session.buffered_usage().0 == 0 {
                if self.bindings[bi]
                    .lease_block_id
                    .is_some_and(|id| self.leases.draining(id))
                {
                    return processed > 0;
                }
                if self.bindings[bi].consumer.is_none() {
                    if session.capacity().in_flight_messages() == 0 {
                        self.bindings[bi].session = None;
                    }
                    return processed > 0;
                }
                if self.bindings[bi]
                    .next_pull_at
                    .is_some_and(|at| Instant::now() < at)
                {
                    return processed > 0;
                }
                let (in_flight_msgs, in_flight_bytes) = self.bindings[bi].held_usage;
                let mut usage = others;
                usage.in_flight_messages += in_flight_msgs;
                usage.in_flight_bytes += in_flight_bytes + self.pending_pubs.pending_bytes();
                usage.reservation_shares += 1;
                usage.reserve_for_large_pull(session.capacity(), true);
                let idle =
                    !self.bindings[bi].is_busy() && session.capacity().oversize_floor().is_none();
                let (cap_msgs, cap_bytes) = if !idle {
                    busy_pull_caps(
                        self.worker_max_in_flight_messages,
                        self.worker_max_in_flight_bytes,
                        &mut usage,
                        max_msgs,
                        max_bytes,
                    )
                } else {
                    idle_pull_caps(
                        self.worker_max_in_flight_bytes,
                        usage.reservation_shares,
                        max_msgs,
                        max_bytes,
                    )
                };
                let (grant_msgs, grant_bytes) = pull_grant_for_binding(
                    self.worker_max_in_flight_messages,
                    self.worker_max_in_flight_bytes,
                    usage,
                    cap_msgs,
                    cap_bytes,
                    in_flight_msgs,
                    in_flight_bytes,
                );
                if grant_msgs == 0 || grant_bytes == 0 {
                    return processed > 0;
                }
                let result = self.issue_pull(bi, grant_msgs, grant_bytes).await;
                let state = &mut self.bindings[bi];
                state.sync_recovery_state();
                let Some(result) = result else {
                    return processed > 0;
                };
                match result {
                    Ok(None) => return processed > 0,
                    Ok(Some(_)) => {}
                    Err(err @ PullError::MessageExceedsMaxBytes { .. }) => {
                        warn!(consumer = %state.durable, error = %err, "pending message exceeds the pull byte budget");
                        state.drain_before_rebind();
                        return processed > 0;
                    }
                    Err(err) => {
                        warn!(consumer = %state.durable, error = %err, "pull request failed; rebinding");
                        state.drain_before_rebind();
                        return processed > 0;
                    }
                }
            }
            let state = &mut self.bindings[bi];
            let Some(session) = state.session.as_mut() else {
                return processed > 0;
            };
            if Instant::now() >= deadline {
                return processed > 0;
            }
            match session
                .next_with_external_timer()
                .now_or_never()
                .unwrap_or(Ok(None))
            {
                Ok(Some(pulled)) => {
                    state.observe_delivery(pulled.pending, Instant::now());
                    processed += 1;
                    let held_before = self.held.len();
                    let length = pulled.byte_len;
                    self.ingest(io, bi, pulled).await;
                    self.bindings[bi].sync_recovery_state();
                    if self.held.len() > held_before {
                        let held = &mut self.bindings[bi].held_usage;
                        held.0 += 1;
                        held.1 += length;
                    }
                    if processed >= MAX_MESSAGES_PER_TURN || self.shutting_down() {
                        return true;
                    }
                }
                Ok(None) => {
                    state.observe_idle();
                    return processed > 0;
                }
                Err(err) => {
                    warn!(consumer = %state.durable, error = %err, "pull stream failed; rebinding");
                    state.drain_before_rebind();
                    return processed > 0;
                }
            }
        }
    }

    async fn issue_pull(
        &mut self,
        bi: usize,
        grant_msgs: usize,
        grant_bytes: usize,
    ) -> Option<jetstream_pull::Result<Option<jetstream_pull::EffectivePull>>> {
        let wait = self.leases.maintenance_wait().min(Duration::from_secs(2));
        let end = Instant::now() + wait;
        let end = self.bindings[bi]
            .session
            .as_ref()?
            .next_heartbeat()
            .map_or(end, |at| at.min(end));
        if Instant::now() >= end {
            return None;
        }
        let mut session = self.bindings[bi].session.take().expect("bound session");
        let result = {
            let pull = session.pull(grant_msgs, grant_bytes);
            tokio::pin!(pull);
            match pull.as_mut().now_or_never() {
                Some(result) => Some(result),
                None => {
                    super::acks::broker_wait(
                        &mut self.bindings,
                        &mut self.shutdown_rx,
                        false,
                        end,
                        pull,
                    )
                    .await
                }
            }
        };
        self.bindings[bi].session = Some(session);
        result
    }

    /// Cancels every open pull so nothing new arrives while draining.
    pub(super) fn stop_pulls(&mut self) {
        for b in &mut self.bindings {
            if let Some(session) = b.session.as_mut() {
                session.settle_active_pull(PullSettlementReason::Cancelled);
            }
        }
    }
}

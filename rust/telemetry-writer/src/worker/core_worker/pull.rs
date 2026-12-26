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

use std::collections::HashMap;
use std::time::{Duration, Instant};

use jetstream_pull::{AckHandle, BindOnlyConsumer, PullConfig, PullError, PullSettlementReason};
use tracing::{debug, info, warn};

pub(super) use self::budget::{BindingState, build_bindings};
use self::budget::{PullBudgetUsage, binding_is_eligible, pull_grant_for_binding};
use super::{CoreWorker, Io};

use futures::FutureExt;
use std::task::Poll;

pub(in crate::worker) fn required_durables(
    active: &[crate::tables::DatasetId], blocks: &[u16], cutover_open: bool,
) -> Vec<String> {
    build_bindings(active, blocks)
        .into_iter()
        .filter(|binding| binding_is_eligible(binding, cutover_open, true))
        .map(|binding| binding.durable)
        .collect()
}

const MAX_IDLE_WAIT: Duration = Duration::from_millis(20);
const MAX_MESSAGES_PER_TURN: usize = 64;
const REBIND_INITIAL: Duration = Duration::from_millis(250);

fn poll_ready<T, U>(
    health: &crate::worker::HealthProbeState,
    items: &mut [T], start: usize, mut poll: impl FnMut(&mut T) -> Poll<U>,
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
        let ready = std::future::poll_fn(|cx| {
            poll_ready(&self.health, &mut self.bindings, start, |state| {
                let Some(session) = state.session.as_mut() else { return Poll::Pending };
                if saturated || !session.capacity().has_active_pull() {
                    return Poll::Pending;
                }
                let polled = {
                    let next = std::pin::pin!(session.next_message());
                    next.poll(cx)
                };
                match polled {
                    Poll::Ready(Ok(Some(msg))) => Poll::Ready(Ok(msg)),
                    Poll::Ready(Err(err)) => Poll::Ready(Err(err)),
                    Poll::Ready(Ok(None)) => { state.observe_idle(); Poll::Pending }
                    Poll::Pending => Poll::Pending,
                }
            })
        });
        tokio::select! {
            biased;
            _ = shutdown.changed() => {}
            _ = tokio::time::sleep(wait) => {}
            (idx, result) = ready => match result {
                Ok(msg) => {
                    if let Ok(info) = msg.message.info() {
                        self.bindings[idx].pending = (Instant::now(), info.pending);
                    }
                    self.ingest(io, idx, msg).await;
                }
                Err(err) => {
                    warn!(error = %err, "pull stream failed; rebinding");
                    self.bindings[idx].drain_before_rebind();
                }
            }
        }
    }

    pub(super) fn pull_config(&self, bi: usize, immediate_retry: bool) -> PullConfig {
        let s = &self.config.initial_settings;
        let mut cfg = PullConfig {
            immediate_retry,
            ..PullConfig::default()
        };
        let max_msgs = self.max_in_flight_messages[bi];
        if max_msgs > 0 {
            cfg.max_messages = max_msgs;
        }
        let max_bytes = self.max_in_flight_bytes[bi];
        if max_bytes > 0 {
            cfg.max_bytes = max_bytes;
        }
        if s.pull_expires_ms > 0 {
            cfg.expires = Duration::from_millis(s.pull_expires_ms);
        }
        if s.progress_interval_ms > 0 {
            cfg.in_progress_interval = Duration::from_millis(s.progress_interval_ms);
        }
        let snap = self.snapshots.settings.load();
        if let Some(entry) = &snap {
            let live = &entry.value;
            if let Some(ms) = live.pull_expires_ms {
                cfg.expires = Duration::from_millis(ms.max(1));
            }
            let progress = live.progress_interval_ms.unwrap_or(cfg.in_progress_interval.as_millis() as u64);
            let wait = live.ack_wait_ms.unwrap_or(s.ack_wait_ms);
            cfg.in_progress_interval = Duration::from_millis(if wait > 0 {
                progress.min(wait / 2).max(1)
            } else { progress.max(1) });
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

    fn worker_pull_budget_usage(&self, binding: usize) -> (PullBudgetUsage, usize, usize) {
        let mut usage = PullBudgetUsage::default();
        let mut messages = 0;
        let mut bytes = 0;
        for (&(bi, _), source) in &self.held {
            usage.in_flight_messages += 1;
            usage.in_flight_bytes += source.message.length;
            if bi == binding {
                messages += 1;
                bytes += source.message.length;
            }
        }
        for (bi, b) in self.bindings.iter().enumerate() {
            let Some(session) = &b.session else { continue };
            usage.reservation_shares += 1;
            let (count, size) = session.buffered_usage();
            usage.in_flight_messages += count;
            usage.in_flight_bytes += size;
            if binding == bi {
                messages += count;
                bytes += size;
            }
            if let Some(active) = session.capacity().active_pull() {
                usage.pending_pull_messages += active.remaining_messages;
                usage.pending_pull_bytes += active.remaining_bytes;
            }
        }
        (usage, messages, bytes)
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
            if self.bindings[bi].session.is_none() && !self.try_bind(io, bi).await {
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
        let turn = Instant::now();
        for offset in 0..len {
            if self.shutting_down()
                || !self.health.is_ready()
                || self.pending_pubs.is_saturated()
                || self.leases.remaining() == Some(Duration::ZERO)
            {
                break;
            }
            let bi = (start + offset) % len;
            let holds_block = self.bindings[bi]
                .lease_block_id
                .is_some_and(|id| self.leases.holds_block(id));
            if !binding_is_eligible(&self.bindings[bi], cutover_open, holds_block) {
                if self.bindings[bi].session.is_some() {
                    self.bindings[bi].unbind(Instant::now());
                }
                continue;
            }
            if self.bindings[bi].session.is_none() {
                continue;
            }
            any |= self.pull_and_ingest(io, bi).await;
            if any && turn.elapsed() >= MAX_IDLE_WAIT {
                self.next_poll_binding = (bi + 1) % len;
                return any;
            }
        }
        self.next_poll_binding = (start + 1) % len;
        any
    }

    async fn try_bind(&mut self, io: &mut Io, bi: usize) -> bool {
        let now = Instant::now();
        if now < self.bindings[bi].next_bind_at {
            return false;
        }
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
            let cfg = self.pull_config(bi, binding.immediate_retry);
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
        let state = &mut self.bindings[bi];
        let consumer = state.consumer.as_mut().expect("consumer set above");
        let bound = match consumer.try_bind_once().await {
            Ok(true) => consumer.start_session(ordered_single_worker),
            Ok(false) => {
                debug!(stream = binding.stream, consumer = %state.durable, "durable not yet created");
                state.unbind(now);
                return false;
            }
            Err(err) => Err(err),
        };
        match bound {
            Ok(session) => {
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
    async fn pull_and_ingest(&mut self, io: &mut Io, bi: usize) -> bool {
        let mut processed = 0usize;
        let max_msgs = self.max_in_flight_messages[bi];
        let max_bytes = self.max_in_flight_bytes[bi];
        loop {
            if !self.health.is_ready() || self.pending_pubs.is_saturated() {
                return processed > 0;
            }
            let Some(session) = self.bindings[bi].session.as_ref() else {
                return processed > 0;
            };
            if !session.capacity().has_active_pull() && session.buffered_usage().0 == 0 {
                if self.bindings[bi].lease_block_id.is_some_and(|id| self.leases.draining(id)) {
                    return processed > 0;
                }
                if self.bindings[bi].consumer.is_none() {
                    if session.capacity().in_flight_messages() == 0 {
                        self.bindings[bi].session = None;
                    }
                    return processed > 0;
                }
                let (mut usage, in_flight_msgs, in_flight_bytes) = self.worker_pull_budget_usage(bi);
                let idle = self.bindings[bi].pending.1 == 0;
                if !idle || session.capacity().oversize_floor().is_some() {
                    usage.reservation_shares = 1;
                }
                let (grant_msgs, grant_bytes) = pull_grant_for_binding(
                    self.worker_max_in_flight_messages,
                    self.worker_max_in_flight_bytes,
                    usage,
                    max_msgs,
                    max_bytes,
                    in_flight_msgs,
                    in_flight_bytes,
                );
                if grant_msgs == 0 || grant_bytes == 0 {
                    return processed > 0;
                }
                let state = &mut self.bindings[bi];
                let Some(session) = state.session.as_mut() else {
                    return processed > 0;
                };
                match session.pull(grant_msgs, grant_bytes).await {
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
            match session.next_message().now_or_never().unwrap_or(Ok(None)) {
                Ok(Some(pulled)) => {
                    if let Ok(info) = pulled.message.info() {
                        state.pending = (Instant::now(), info.pending);
                    }
                    processed += 1;
                    self.ingest(io, bi, pulled).await;
                    if processed >= MAX_MESSAGES_PER_TURN || self.shutting_down() {
                        return true;
                    }
                }
                Ok(None) => { state.observe_idle(); return processed > 0; }
                Err(err) => {
                    warn!(consumer = %state.durable, error = %err, "pull stream failed; rebinding");
                    state.drain_before_rebind();
                    return processed > 0;
                }
            }
        }
    }

    /// Cancels every open pull so nothing new arrives while draining.
    pub(super) fn stop_pulls(&mut self) {
        for b in &mut self.bindings {
            if let Some(session) = b.session.as_mut() {
                session.settle_active_pull(PullSettlementReason::Cancelled);
            }
        }
    }

    /// Immediately `-NAK`s every delivery still held before `deadline` so
    /// another replica takes it now instead of waiting for `ack_wait`.
    pub(super) async fn hand_back_remaining_with_deadline(
        &mut self,
        io: &mut Io,
        deadline: Instant,
    ) {
        let mut per_binding: HashMap<usize, Vec<AckHandle>> = HashMap::new();
        let mut orphans = Vec::new();
        let held = self.tracker.drain_all_held();
        for b in &mut self.bindings {
            orphans.append(&mut b.pending_acks);
        }
        for handle in held.into_iter().chain(orphans) {
            match self.binding_index(&handle.stream, &handle.consumer) {
                Some(bi) => per_binding.entry(bi).or_default().push(handle),
                None => orphans_nak(io, handle, deadline).await,
            }
        }
        let mut naked = 0u64;
        for bi in 0..self.bindings.len() {
            if Instant::now() >= deadline {
                warn!("shutdown hand-back deadline reached before completing all bindings");
                break;
            }
            let handles = per_binding.remove(&bi).unwrap_or_default();
            let count = handles.len() as u64;
            let state = &mut self.bindings[bi];
            let fut = async {
                match state.session.as_mut() {
                    Some(session) => session.shutdown_handoff(handles).await.map(|_| ()),
                    None if handles.is_empty() => Ok(()),
                    None => {
                        let mut batcher = jetstream_pull::AckBatcher::new(
                            io.client.clone(),
                            async_nats::jetstream::consumer::AckPolicy::Explicit,
                            false,
                        );
                        batcher.nack_all_immediate(handles).await.map(|_| ())
                    }
                }
            };
            match tokio::time::timeout_at(deadline.into(), fut).await {
                Ok(Ok(())) => naked += count,
                Ok(Err(err)) => {
                    warn!(consumer = %state.durable, error = %err, "shutdown hand-back failed")
                }
                Err(_) => {
                    warn!(consumer = %state.durable, "shutdown hand-back timed out")
                }
            }
        }
        self.held.clear();
        self.metrics
            .messages_naked
            .fetch_add(naked, std::sync::atomic::Ordering::Relaxed);
    }
}

async fn orphans_nak(io: &mut Io, handle: AckHandle, deadline: Instant) {
    let mut batcher = jetstream_pull::AckBatcher::new(
        io.client.clone(),
        async_nats::jetstream::consumer::AckPolicy::Explicit,
        false,
    );
    match tokio::time::timeout_at(deadline.into(), batcher.send_immediate_nak(handle)).await {
        Ok(Ok(())) => {}
        Ok(Err(err)) => warn!(error = %err, "shutdown hand-back failed"),
        Err(_) => warn!("shutdown orphan hand-back timed out"),
    }
}

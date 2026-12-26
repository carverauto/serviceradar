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

use std::collections::HashMap;
use std::time::{Duration, Instant};

use jetstream_pull::{
    AckHandle, BindOnlyConsumer, PullConfig, PullError, PullSession, PullSettlementReason,
};
use tracing::{debug, info, warn};

use super::{CoreWorker, Io};
use crate::worker::routing::Binding;

const MIN_WAIT: Duration = Duration::from_millis(1);
const MAX_IDLE_WAIT: Duration = Duration::from_millis(20);
const MAX_MESSAGES_PER_TURN: usize = 64;
const REBIND_INITIAL: Duration = Duration::from_millis(250);
const REBIND_MAX: Duration = Duration::from_secs(10);

pub(super) struct BindingState {
    pub(super) binding: Binding,
    pub(super) durable: String,
    pub(super) lease_block_id: Option<u16>,
    pub(super) consumer: Option<BindOnlyConsumer>,
    pub(super) session: Option<PullSession>,
    pub(super) pending_acks: Vec<AckHandle>,
    next_bind_at: Instant,
    bind_backoff: Duration,
    idle_wait: Duration,
}

impl BindingState {
    pub(super) fn new(binding: Binding, durable: String, lease_block_id: Option<u16>) -> Self {
        Self {
            binding,
            durable,
            lease_block_id,
            consumer: None,
            session: None,
            pending_acks: Vec::new(),
            next_bind_at: Instant::now(),
            bind_backoff: REBIND_INITIAL,
            idle_wait: MIN_WAIT,
        }
    }

    pub(super) fn unbind(&mut self, now: Instant) {
        if let Some(mut session) = self.session.take() {
            session.settle_active_pull(PullSettlementReason::Cancelled);
        }
        if let Some(consumer) = self.consumer.as_mut() {
            consumer.mark_unbound();
        }
        self.next_bind_at = now + self.bind_backoff;
        self.bind_backoff = (self.bind_backoff * 2).min(REBIND_MAX);
    }
}

impl CoreWorker {
    fn pull_config(&self, bi: usize, immediate_retry: bool) -> PullConfig {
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
        cfg
    }

    /// Binds every enabled, eligible durable BEFORE readiness or pulling begins.
    ///
    /// Returns `true` iff every enabled, eligible binding currently has a bound
    /// session (and holds its required block lease, when block-leased).
    pub(super) async fn bind_eligible(&mut self, io: &mut Io) -> bool {
        let mut all_bound = true;
        for bi in 0..self.bindings.len() {
            if self.shutting_down() {
                return false;
            }
            let dataset = self.bindings[bi].binding.dataset;
            if !self.cutover_gate.allows_dataset(dataset) {
                continue;
            }
            if self.bindings[bi].session.is_none() && !self.try_bind(io, bi).await {
                all_bound = false;
            }
        }
        all_bound
    }

    /// Pulls and ingests from already-bound eligible bindings. Never binds here;
    /// a lost binding drops readiness until [`bind_eligible`](Self::bind_eligible)
    /// succeeds for every eligible binding again.
    pub(super) async fn poll_bindings(&mut self, io: &mut Io) -> bool {
        let mut any = false;
        for bi in 0..self.bindings.len() {
            if self.shutting_down() {
                return any;
            }
            let dataset = self.bindings[bi].binding.dataset;
            if !self.cutover_gate.allows_dataset(dataset) {
                continue;
            }
            if self.bindings[bi].session.is_none() {
                continue;
            }
            any |= self.pull_and_ingest(io, bi).await;
        }
        any
    }

    async fn try_bind(&mut self, io: &mut Io, bi: usize) -> bool {
        let now = Instant::now();
        if now < self.bindings[bi].next_bind_at {
            return false;
        }
        let binding = self.bindings[bi].binding;
        let lease_block_id = self.bindings[bi].lease_block_id;
        let ordered_single_worker = if binding.block_leased
            && let Some(block_id) = lease_block_id
        {
            if !self
                .leases
                .ensure_block(&io.js, block_id, &self.metrics)
                .await
            {
                if self.leases.has_assigned_blocks() {
                    self.bindings[bi].unbind(now);
                    return false;
                }
                false
            } else {
                true
            }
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
                    "bound durable"
                );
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
            let state = &mut self.bindings[bi];
            let Some(session) = state.session.as_mut() else {
                return processed > 0;
            };
            if !session.capacity().has_active_pull() {
                let free_msgs = max_msgs.saturating_sub(session.capacity().in_flight_messages());
                let free_bytes = max_bytes.saturating_sub(session.capacity().in_flight_bytes());
                if free_msgs == 0 || free_bytes == 0 {
                    return processed > 0;
                }
                match session.pull(free_msgs, free_bytes).await {
                    Ok(_) => {}
                    Err(err @ PullError::MessageExceedsMaxBytes { .. }) => {
                        warn!(consumer = %state.durable, error = %err, "pending message exceeds the pull byte budget");
                        state.unbind(Instant::now());
                        return processed > 0;
                    }
                    Err(err) => {
                        warn!(consumer = %state.durable, error = %err, "pull request failed; rebinding");
                        state.unbind(Instant::now());
                        return processed > 0;
                    }
                }
            }
            let wait = if processed > 0 {
                MIN_WAIT
            } else {
                state.idle_wait
            };
            match session.next_message_timeout(wait).await {
                Ok(Some(pulled)) => {
                    state.idle_wait = MIN_WAIT;
                    processed += 1;
                    self.ingest(io, bi, pulled).await;
                    if processed >= MAX_MESSAGES_PER_TURN || self.shutting_down() {
                        return true;
                    }
                }
                Ok(None) => {
                    if processed == 0 {
                        state.idle_wait = (state.idle_wait * 2).min(MAX_IDLE_WAIT);
                    }
                    return processed > 0;
                }
                Err(err) => {
                    warn!(consumer = %state.durable, error = %err, "pull stream failed; rebinding");
                    state.unbind(Instant::now());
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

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
    pub(super) consumer: Option<BindOnlyConsumer>,
    pub(super) session: Option<PullSession>,
    pub(super) pending_acks: Vec<AckHandle>,
    next_bind_at: Instant,
    bind_backoff: Duration,
    idle_wait: Duration,
}

impl BindingState {
    pub(super) fn new(binding: Binding, durable: String) -> Self {
        Self {
            binding,
            durable,
            consumer: None,
            session: None,
            pending_acks: Vec::new(),
            next_bind_at: Instant::now(),
            bind_backoff: REBIND_INITIAL,
            idle_wait: MIN_WAIT,
        }
    }

    fn unbind(&mut self, now: Instant) {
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
    fn pull_config(&self, immediate_retry: bool) -> PullConfig {
        let s = &self.config.initial_settings;
        let mut cfg = PullConfig {
            immediate_retry,
            ..PullConfig::default()
        };
        if s.pull_batch_size > 0 {
            cfg.max_messages = s.pull_batch_size as usize;
        }
        if s.pull_max_bytes > 0 {
            cfg.max_bytes = s.pull_max_bytes as usize;
        }
        if s.pull_expires_ms > 0 {
            cfg.expires = Duration::from_millis(s.pull_expires_ms);
        }
        if s.progress_interval_ms > 0 {
            cfg.in_progress_interval = Duration::from_millis(s.progress_interval_ms);
        }
        cfg
    }

    /// One pass over every binding: bind if due, keep one pull open, and
    /// process the messages that have arrived.
    pub(super) async fn poll_bindings(&mut self, io: &mut Io) {
        let mut any = false;
        for bi in 0..self.bindings.len() {
            if self.shutting_down() {
                return;
            }
            let dataset = self.bindings[bi].binding.dataset;
            if !self.cutover_gate.allows_dataset(dataset) {
                continue;
            }
            if self.bindings[bi].session.is_none() && !self.try_bind(io, bi).await {
                continue;
            }
            any |= self.pull_and_ingest(io, bi).await;
        }
        if !any && self.bindings.iter().all(|b| b.session.is_none()) {
            let mut rx = self.shutdown_rx.clone();
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_millis(100)) => {}
                _ = rx.changed() => {}
            }
        }
    }

    async fn try_bind(&mut self, io: &mut Io, bi: usize) -> bool {
        let now = Instant::now();
        if now < self.bindings[bi].next_bind_at {
            return false;
        }
        let binding = self.bindings[bi].binding;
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
        let state = &mut self.bindings[bi];
        let consumer = state.consumer.as_mut().expect("consumer set above");
        let bound = match consumer.try_bind_once().await {
            Ok(true) => consumer.start_session(false),
            Ok(false) => {
                debug!(stream = binding.stream, consumer = %state.durable, "durable not yet created");
                state.unbind(now);
                return false;
            }
            Err(err) => Err(err),
        };
        match bound {
            Ok(session) => {
                info!(stream = binding.stream, consumer = %state.durable, "bound durable");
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
        loop {
            let state = &mut self.bindings[bi];
            let Some(session) = state.session.as_mut() else {
                return processed > 0;
            };
            if !session.capacity().has_active_pull() {
                match session.pull(usize::MAX, usize::MAX).await {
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

    /// Immediately `-NAK`s every delivery still held so another replica takes
    /// it now instead of after `ack_wait`.
    pub(super) async fn hand_back_remaining(&mut self, io: &mut Io) {
        let mut per_binding: HashMap<usize, Vec<AckHandle>> = HashMap::new();
        let mut orphans = Vec::new();
        let held = self.tracker.drain_all_held();
        for b in &mut self.bindings {
            orphans.append(&mut b.pending_acks);
        }
        for handle in held.into_iter().chain(orphans) {
            match self.binding_index(&handle.stream, &handle.consumer) {
                Some(bi) => per_binding.entry(bi).or_default().push(handle),
                None => orphans_nak(io, handle).await,
            }
        }
        let mut naked = 0u64;
        for bi in 0..self.bindings.len() {
            let handles = per_binding.remove(&bi).unwrap_or_default();
            let count = handles.len() as u64;
            let state = &mut self.bindings[bi];
            let result = match state.session.as_mut() {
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
            };
            match result {
                Ok(()) => naked += count,
                Err(err) => {
                    warn!(consumer = %state.durable, error = %err, "shutdown hand-back failed")
                }
            }
        }
        self.held.clear();
        self.metrics
            .messages_naked
            .fetch_add(naked, std::sync::atomic::Ordering::Relaxed);
    }
}

async fn orphans_nak(io: &mut Io, handle: AckHandle) {
    let mut batcher = jetstream_pull::AckBatcher::new(
        io.client.clone(),
        async_nats::jetstream::consumer::AckPolicy::Explicit,
        false,
    );
    if let Err(err) = batcher.send_immediate_nak(handle).await {
        warn!(error = %err, "shutdown hand-back failed");
    }
}

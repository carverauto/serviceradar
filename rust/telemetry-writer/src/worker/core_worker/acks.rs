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

//! Batched `+ACK` of messages whose every load committed. A handle stays
//! queued until its acknowledgement flush succeeds.

use std::sync::atomic::Ordering;
use std::time::Instant;

use jetstream_pull::AckBatcher;
use tracing::warn;

use super::{BindingState, CoreWorker, Io};

impl CoreWorker {
    /// Moves ack-ready handles from the tracker onto their binding's queue.
    pub(super) fn collect_ack_ready(&mut self) {
        while let Some(handle) = self.tracker.pop_ack_ready() {
            match self.binding_index(&handle) {
                Some(bi) => self.bindings[bi].pending_acks.push(handle),
                None => {
                    warn!(stream = %handle.stream, consumer = %handle.consumer, "ack-ready message for an unknown binding")
                }
            }
        }
    }

    /// Sends one pipelined `+ACK` flush per binding bounded by optional `deadline`;
    /// on failure the handles are kept and the flush is retried on the next pass.
    pub(super) async fn flush_acks_with_deadline(
        &mut self,
        io: &mut Io,
        deadline: Option<Instant>,
    ) {
        let draining = deadline.is_some();
        let deadline =
            deadline.unwrap_or_else(|| Instant::now() + self.config.shutdown_drain_timeout);
        let deadline = self.lease_deadline(Some(deadline)).unwrap();
        self.collect_ack_ready();
        for bi in 0..self.bindings.len() {
            if self.bindings[bi].pending_acks.is_empty() {
                continue;
            }
            if Instant::now() >= deadline {
                return;
            }
            let pending = std::mem::take(&mut self.bindings[bi].pending_acks);
            let result = broker_wait(
                &mut self.bindings,
                &mut self.shutdown_rx,
                draining,
                deadline,
                AckBatcher::flush_explicit(&io.client, &pending),
            )
            .await;
            self.bindings[bi].pending_acks = pending;
            let Some(flush_res) = result else {
                if !self.shutting_down() || draining {
                    warn!(consumer = %self.bindings[bi].durable, "batched +ACK flush timed out");
                }
                return;
            };
            if let Err(err) = flush_res {
                warn!(
                    consumer = %self.bindings[bi].durable,
                    pending = self.bindings[bi].pending_acks.len(),
                    error = %err,
                    "batched +ACK flush failed; retrying"
                );
                continue;
            }
            let state = &mut self.bindings[bi];
            let acked = state.pending_acks.len() as u64;
            for handle in state.pending_acks.drain(..) {
                if let Some(session) = state.session.as_mut() {
                    session.mark_settled(&handle);
                }
                self.held.remove(&(bi, handle.consumer_sequence));
            }
            self.metrics
                .messages_acked
                .fetch_add(acked, Ordering::Relaxed);
        }
    }
    /// Immediately `-NAK`s every delivery still held before `deadline` so
    /// another replica takes it now instead of waiting for `ack_wait`.
    pub(super) async fn hand_back_remaining_with_deadline(
        &mut self,
        io: &mut Io,
        deadline: Instant,
    ) -> Option<std::collections::HashMap<u16, jetstream_pull::lease::ReturnedDeliveries>> {
        self.handback.extend(self.tracker.drain_all_held());
        for binding in &mut self.bindings {
            self.handback.append(&mut binding.pending_acks);
            if let Some(session) = &mut binding.session {
                session.drain_buffered_handles(&mut self.handback);
            }
        }
        self.held.clear();
        self.handback
            .sort_unstable_by_key(|handle| handle.stream_sequence);
        let mut batcher = jetstream_pull::AckBatcher::new(
            io.client.clone(),
            async_nats::jetstream::consumer::AckPolicy::Explicit,
            false,
        );
        let send =
            batcher.nack_all_immediate(self.handback.iter().map(super::ingest::clone_handle));
        match tokio::time::timeout_at(deadline.into(), send).await {
            Ok(Ok(report)) => {
                let mut returned = std::collections::HashMap::new();
                for handle in &self.handback {
                    if let Some(id) = self
                        .binding_index(handle)
                        .and_then(|bi| self.bindings[bi].lease_block_id)
                    {
                        returned
                            .entry(id)
                            .or_insert_with(jetstream_pull::lease::ReturnedDeliveries::default)
                            .record(handle);
                    }
                }
                self.handback.clear();
                self.metrics.messages_naked.fetch_add(
                    report.naks_sent as u64,
                    std::sync::atomic::Ordering::Relaxed,
                );
                return Some(returned);
            }
            Ok(Err(err)) => warn!(error = %err, "shutdown hand-back failed"),
            Err(_) => warn!("shutdown hand-back timed out"),
        }
        None
    }
}

impl CoreWorker {
    pub(super) fn next_heartbeat(&self) -> Option<Instant> {
        next_heartbeat(&self.bindings)
    }

    pub(super) async fn heartbeat_if_due(&mut self, deadline: Instant) {
        if self.next_heartbeat().is_none_or(|at| at > Instant::now()) {
            return;
        }
        let deadline = self.lease_deadline(Some(deadline)).unwrap();
        send_progress(&mut self.bindings, deadline).await;
    }
}

fn next_heartbeat(bindings: &[BindingState]) -> Option<Instant> {
    bindings
        .iter()
        .filter_map(|b| b.session.as_ref()?.next_heartbeat())
        .min()
}

async fn send_progress(bindings: &mut [BindingState], deadline: Instant) {
    for b in bindings {
        if Instant::now() >= deadline {
            return;
        }
        if let Some(session) = b.session.as_mut()
            && let Err(err) = session.send_due_heartbeats(deadline).await
        {
            warn!(consumer = %b.durable, error = %err, "progress heartbeat failed");
        }
    }
}

pub(super) async fn broker_wait<T>(
    bindings: &mut [BindingState],
    stop: &mut tokio::sync::watch::Receiver<bool>,
    draining: bool,
    deadline: Instant,
    work: impl std::future::Future<Output = T>,
) -> Option<T> {
    tokio::select! {
        biased;
        _ = stop.wait_for(|s| *s), if !draining => None,
        _ = tokio::time::sleep_until(deadline.into()) => None,
        result = with_progress(bindings, deadline, work) => Some(result),
    }
}

pub(super) async fn with_progress<T>(
    bindings: &mut [BindingState],
    deadline: Instant,
    work: impl std::future::Future<Output = T>,
) -> T {
    tokio::pin!(work);
    let mut next = next_heartbeat(bindings);
    if next.is_some_and(|at| at <= Instant::now()) {
        send_progress(bindings, deadline).await;
        next = next_heartbeat(bindings);
    }
    while let Some(at) = next.filter(|at| *at < deadline) {
        if Instant::now() >= deadline {
            break;
        }
        tokio::select! {
            biased;
            result = &mut work => return result,
            _ = tokio::time::sleep_until(at.into()) => send_progress(bindings, deadline).await,
        }
        next = next_heartbeat(bindings);
    }
    work.await
}

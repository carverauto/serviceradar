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

use async_nats::jetstream::consumer::AckPolicy;
use jetstream_pull::AckBatcher;
use tracing::warn;

use super::ingest::clone_handle;
use super::{CoreWorker, Io};

impl CoreWorker {
    /// Moves ack-ready handles from the tracker onto their binding's queue.
    pub(super) fn collect_ack_ready(&mut self) {
        while let Some(handle) = self.tracker.pop_ack_ready() {
            match self.binding_index(&handle.stream, &handle.consumer) {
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
        let deadline = self.lease_deadline(deadline);
        self.collect_ack_ready();
        for bi in 0..self.bindings.len() {
            if self.bindings[bi].pending_acks.is_empty() {
                continue;
            }
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return;
            }
            let mut batcher = AckBatcher::new(io.client.clone(), AckPolicy::Explicit, false);
            batcher.queue_acks(self.bindings[bi].pending_acks.iter().map(clone_handle));
            let flush_res = match deadline {
                Some(d) => match tokio::time::timeout_at(d.into(), batcher.flush()).await {
                    Ok(res) => res,
                    Err(_) => {
                        warn!(
                            consumer = %self.bindings[bi].durable,
                            pending = self.bindings[bi].pending_acks.len(),
                            "batched +ACK flush timed out at shutdown deadline"
                        );
                        return;
                    }
                },
                None => batcher.flush().await,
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
}

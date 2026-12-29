// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Pre-encoded concurrent `FlowBatch` submission loop and reusable in-flight
//! slot storage shared by `publisher.rs` and the steady-state zero-allocation
//! regression test.

use std::pin::Pin;
use std::sync::Arc;
use std::task::Poll;
use std::time::{Duration, Instant};

use bytes::Bytes;
use jetstream_push::{PushClient, PushError, SlotFuture};

/// TTL for messages that never reached socket enqueue (disconnect / channel hold).
/// Separate from the duplicate-window horizon — no duplicate risk until first send.
pub(crate) const NEVER_ATTEMPTED_QUEUE_TTL_SECS: u64 = 900;

/// Max concurrent JetStream publish+ACK futures (bounds worst-case pass time).
pub(crate) const PUBLISH_CONCURRENCY: usize = 32;

/// Protobuf content type for batched `FlowMessage` frames on `flows.raw.*`.
/// Wire layout: standard protobuf `message FlowBatch { repeated bytes flows = 1; }`
/// (repeated tag `0x0a`, LEB128 varint length, encoded `FlowMessage` bytes).
pub const FLOW_BATCH_CONTENT_TYPE: &str = "application/x-serviceradar-flow-batch-v1";

#[derive(Debug, Clone)]
pub(crate) struct PendingPublish {
    pub(crate) subject: Arc<str>,
    pub(crate) payload: Bytes,
    pub(crate) msg_id: String,
    pub(crate) flow_count: usize,
    pub(crate) content_type: Option<&'static str>,
    /// UDP accept / first channel enqueue (never-attempted TTL basis).
    pub(crate) ingress_at: Instant,
    /// When the message was first attempted on the publishing socket.
    pub(crate) first_attempt_at: Option<Instant>,
    /// Sticky: once an ACK was ambiguous, never switch to never-attempted TTL
    /// (a later definitive negative must not clear the uncertainty horizon).
    pub(crate) ever_ambiguous: bool,
}

impl PendingPublish {
    #[cfg(test)]
    pub(crate) fn mark_attempted(self) -> Self {
        self.mark_attempted_at(Instant::now())
    }

    pub(crate) fn mark_attempted_at(mut self, at: Instant) -> Self {
        if self.first_attempt_at.is_none() {
            self.first_attempt_at = Some(at);
        }
        self
    }

    #[cfg(test)]
    pub(crate) fn mark_ambiguous(self) -> Self {
        self.mark_ambiguous_at(Instant::now())
    }

    pub(crate) fn mark_ambiguous_at(mut self, at: Instant) -> Self {
        self.ever_ambiguous = true;
        if self.first_attempt_at.is_none() {
            self.first_attempt_at = Some(at);
        }
        self
    }

    /// Clear attempt only when never ambiguous — after uncertain enqueues we
    /// must keep the duplicate-window horizon for the rest of the item's life.
    pub(crate) fn clear_attempt_if_certain(mut self) -> Self {
        if !self.ever_ambiguous {
            self.first_attempt_at = None;
        }
        self
    }
}

pub(crate) struct InFlightFlow {
    item: PendingPublish,
    bytes: usize,
    submitted_at: Instant,
    fut: SlotFuture,
}

/// Reusable in-flight storage so steady-state publish groups do not allocate a
/// new `Vec<InFlightFlow>` per group.
pub(crate) struct PublishScratch {
    in_flight: Vec<InFlightFlow>,
}

impl Default for PublishScratch {
    fn default() -> Self {
        Self::new()
    }
}

impl PublishScratch {
    pub(crate) fn new() -> Self {
        Self {
            in_flight: Vec::with_capacity(PUBLISH_CONCURRENCY),
        }
    }
}

pub(crate) fn past_retry_horizon(item: &PendingPublish, max_attempt_age: Duration) -> bool {
    match item.first_attempt_at {
        Some(at) => {
            if max_attempt_age.is_zero() {
                true
            } else {
                at.elapsed() > max_attempt_age
            }
        }
        None => item.ingress_at.elapsed() > Duration::from_secs(NEVER_ATTEMPTED_QUEUE_TTL_SECS),
    }
}

pub(crate) fn horizon_reason(item: &PendingPublish, max_attempt_age: Duration) -> String {
    match item.first_attempt_at {
        Some(at) => format!(
            "first_attempt_age {:?} > max_retry_age {:?}",
            at.elapsed(),
            max_attempt_age
        ),
        None => format!(
            "ingress_age {:?} > never_attempted_ttl {:?}",
            item.ingress_at.elapsed(),
            Duration::from_secs(NEVER_ATTEMPTED_QUEUE_TTL_SECS)
        ),
    }
}

pub(crate) enum GroupEvent {
    Expired(PendingPublish),
    NotReady(PendingPublish),
    SubmitErr(PendingPublish, PushError),
    Ack(PendingPublish, usize),
    AckErr(PendingPublish, PushError, Instant),
}

/// Submits up to [`PUBLISH_CONCURRENCY`] pre-encoded flow batches through
/// `push.submit_slot` into `scratch.in_flight` and concurrently drains every
/// slot future without heap allocation.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn submit_and_drain_group(
    push: &PushClient,
    expected_stream: &[u8],
    expected_domain: Option<&[u8]>,
    ack_timeout: Duration,
    max_retry_age: Duration,
    scratch: &mut PublishScratch,
    is_ready: impl Fn() -> bool,
    mut next_item: impl FnMut() -> Option<PendingPublish>,
    mut on_event: impl FnMut(GroupEvent),
) {
    scratch.in_flight.clear();

    while scratch.in_flight.len() < PUBLISH_CONCURRENCY {
        let Some(item) = next_item() else {
            break;
        };
        if past_retry_horizon(&item, max_retry_age) {
            on_event(GroupEvent::Expired(item));
            continue;
        }
        if !is_ready() {
            on_event(GroupEvent::NotReady(item));
            continue;
        }

        let bytes = item.payload.len();
        let mut ct_hdr = [(b"Content-Type".as_slice(), b"".as_slice())];
        let extra_headers: &[(&[u8], &[u8])] = if let Some(ct) = item.content_type {
            ct_hdr[0].1 = ct.as_bytes();
            &ct_hdr
        } else {
            &[]
        };

        let submitted_at = Instant::now();
        match push
            .submit_slot(
                item.subject.as_bytes(),
                expected_stream,
                expected_domain,
                item.msg_id.as_bytes(),
                extra_headers,
                item.payload.clone(),
                ack_timeout,
            )
            .await
        {
            Ok(fut) => {
                scratch.in_flight.push(InFlightFlow {
                    item,
                    bytes,
                    submitted_at,
                    fut,
                });
            }
            Err(err) => {
                on_event(GroupEvent::SubmitErr(item, err));
            }
        }
    }

    if !scratch.in_flight.is_empty() {
        let in_flight = &mut scratch.in_flight;
        std::future::poll_fn(|cx| {
            let mut idx = 0;
            while idx < in_flight.len() {
                match Pin::new(&mut in_flight[idx].fut).poll(cx) {
                    Poll::Ready(res) => {
                        let finished = in_flight.swap_remove(idx);
                        match res {
                            Ok(_ack) => on_event(GroupEvent::Ack(finished.item, finished.bytes)),
                            Err(err) => on_event(GroupEvent::AckErr(
                                finished.item,
                                err,
                                finished.submitted_at,
                            )),
                        }
                    }
                    Poll::Pending => idx += 1,
                }
            }
            if in_flight.is_empty() {
                Poll::Ready(())
            } else {
                Poll::Pending
            }
        })
        .await;
    }
}

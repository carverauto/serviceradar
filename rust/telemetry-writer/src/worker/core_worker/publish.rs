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

//! JetStream publishes of candidates, state inputs, republishes and dead
//! letters. A refused publish is retried in place until it has a PubAck
//! (design D13); only shutdown interrupts it.

use std::sync::atomic::Ordering;
use std::time::Duration;

use async_nats::HeaderMap;
use async_nats::jetstream::context::PublishErrorKind;
use async_nats::jetstream::publish::PublishAck;
use bytes::Bytes;
use serviceradar_telemetry_proto::{StateFamily, candidate_subject, state_input_subject};
use tokio::sync::watch;
use tracing::{debug, warn};

use super::{CoreWorker, Io};
use crate::worker::nats::prost_encode_bytes;

/// Outcome of a publish that may reach a subject without a stream.
pub(super) enum Published {
    Acked(PublishAck),
    NoStream,
}

/// Publishes until JetStream acknowledges, or returns `None` on shutdown.
pub(super) async fn publish_until_acked(
    js: &async_nats::jetstream::Context,
    shutdown: &watch::Receiver<bool>,
    subject: String,
    headers: HeaderMap,
    payload: Bytes,
    max_backoff: Duration,
) -> Option<Published> {
    let mut backoff = Duration::from_millis(100);
    let mut attempt = 0u32;
    loop {
        let result = match js
            .publish_with_headers(subject.clone(), headers.clone(), payload.clone())
            .await
        {
            Ok(fut) => fut.await,
            Err(err) => Err(err),
        };
        match result {
            Ok(ack) => return Some(Published::Acked(ack)),
            Err(err) if err.kind() == PublishErrorKind::StreamNotFound => {
                return Some(Published::NoStream);
            }
            Err(err) => {
                attempt += 1;
                if attempt.is_power_of_two() {
                    warn!(%subject, attempt, error = %err, "JetStream publish refused; retrying");
                }
            }
        }
        if *shutdown.borrow() {
            return None;
        }
        let mut rx = shutdown.clone();
        tokio::select! {
            _ = tokio::time::sleep(backoff) => {}
            _ = rx.changed() => return None,
        }
        backoff = (backoff * 2).min(max_backoff);
    }
}

fn msg_id_headers(id: &str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if !id.is_empty() {
        headers.insert("Nats-Msg-Id", id);
    }
    headers
}

impl CoreWorker {
    fn publish_backoff_max(&self) -> Duration {
        Duration::from_millis(
            self.config
                .initial_settings
                .publish_retry_backoff_max_ms
                .max(1_000),
        )
    }

    /// Publishes the outputs of the current message. Returns `false` if
    /// shutdown interrupted it; the message is then handed back unacknowledged.
    pub(super) async fn publish_outputs(&mut self, io: &mut Io) -> bool {
        if self.outputs.is_empty() {
            return true;
        }
        let max = self.publish_backoff_max();
        let outputs = std::mem::take(&mut self.outputs);
        let ok = self.publish_taken(io, &outputs, max).await;
        self.outputs = outputs;
        self.outputs.clear();
        ok
    }

    async fn publish_taken(
        &mut self,
        io: &mut Io,
        outputs: &crate::transforms::TransformOutputs,
        max: Duration,
    ) -> bool {
        for candidate in &outputs.candidates {
            let subject =
                candidate_subject(candidate.block as u8, candidate.virtual_partition as u16);
            let id = hex::encode(&candidate.candidate_id);
            let payload = prost_encode_bytes(candidate);
            match publish_until_acked(
                &io.js,
                &self.shutdown_rx,
                subject,
                msg_id_headers(&id),
                payload,
                max,
            )
            .await
            {
                Some(Published::Acked(_)) => {
                    self.metrics
                        .candidates_published
                        .fetch_add(1, Ordering::Relaxed);
                }
                Some(Published::NoStream) => {
                    warn!(rule_id = %candidate.rule_id, "candidate stream missing; candidate not published");
                }
                None => return false,
            }
        }
        for input in &outputs.state_inputs {
            let Ok(family) = StateFamily::try_from(input.family) else {
                warn!(
                    family = input.family,
                    "state input with unknown family dropped"
                );
                continue;
            };
            let subject = state_input_subject(family, input.block as u8);
            let payload = prost_encode_bytes(input);
            match publish_until_acked(
                &io.js,
                &self.shutdown_rx,
                subject,
                msg_id_headers(&input.idempotency_key),
                payload,
                max,
            )
            .await
            {
                Some(Published::Acked(_)) => {
                    self.metrics
                        .state_inputs_published
                        .fetch_add(1, Ordering::Relaxed);
                }
                Some(Published::NoStream) => {
                    warn!(
                        family = input.family,
                        "STATE_V1 stream missing; state input not published"
                    );
                }
                None => return false,
            }
        }
        for republish in &outputs.republishes {
            let mut headers = HeaderMap::new();
            for (k, v) in &republish.headers {
                headers.insert(k.as_str(), v.as_str());
            }
            match publish_until_acked(
                &io.js,
                &self.shutdown_rx,
                republish.subject.clone(),
                headers.clone(),
                republish.payload.clone(),
                max,
            )
            .await
            {
                Some(Published::Acked(_)) => {}
                Some(Published::NoStream) => {
                    if let Err(err) = io
                        .client
                        .publish_with_headers(
                            republish.subject.clone(),
                            headers,
                            republish.payload.clone(),
                        )
                        .await
                    {
                        debug!(subject = %republish.subject, error = %err, "core republish failed");
                    }
                }
                None => return false,
            }
        }
        for notification in &outputs.notifications {
            let subject = serviceradar_telemetry_proto::notify_subject(&notification.dataset);
            if let Err(err) = io
                .client
                .publish(subject, prost_encode_bytes(notification))
                .await
            {
                debug!(error = %err, "flush notification publish failed");
            }
        }
        true
    }
}

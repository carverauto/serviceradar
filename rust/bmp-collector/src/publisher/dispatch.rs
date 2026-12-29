// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Pre-encoded JetStream submission path shared by [`super::Publisher`] and the
//! steady-state zero-allocation regression test.

use anyhow::{Context, Result};
use bytes::Bytes;
use jetstream_push::{IngressIdGenerator, PushClient, PushError};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

pub(crate) struct PublishBudget {
    pub(crate) since: Instant,
    pub(crate) messages: u64,
    pub(crate) bytes: u64,
}

impl Default for PublishBudget {
    fn default() -> Self {
        Self {
            since: Instant::now(),
            messages: 0,
            bytes: 0,
        }
    }
}

impl PublishBudget {
    pub(crate) fn admit_limits(
        &mut self,
        bytes: u64,
        max_messages_per_second: u64,
        max_bytes_per_second: u64,
        now: Instant,
        on_reject: impl FnOnce(),
    ) -> Result<Duration> {
        if bytes > max_bytes_per_second {
            on_reject();
            anyhow::bail!("BMP update exceeds the serialized byte budget");
        }
        let mut elapsed = now.duration_since(self.since);
        if elapsed >= Duration::from_secs(1) {
            *self = Self {
                since: now,
                messages: 0,
                bytes: 0,
            };
            elapsed = Duration::ZERO;
        }
        if self.messages >= max_messages_per_second || bytes > max_bytes_per_second - self.bytes {
            return Ok(Duration::from_secs(1) - elapsed);
        }
        self.messages += 1;
        self.bytes += bytes;
        Ok(Duration::ZERO)
    }
}

#[derive(Clone)]
pub(crate) struct PublishDispatcher {
    pub(crate) cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
    pub(crate) push: PushClient,
    pub(crate) stream_name: Arc<str>,
    pub(crate) domain: Option<Arc<str>>,
    pub(crate) publish_timeout: Duration,
    pub(crate) publish_messages_per_second: u64,
    pub(crate) publish_bytes_per_second: u64,
    pub(crate) budget: Arc<Mutex<PublishBudget>>,
    pub(crate) msg_id_prefix: [u8; 16],
    pub(crate) msg_id_seq: Arc<AtomicU64>,
}

impl PublishDispatcher {
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn new(
        cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
        push: PushClient,
        stream_name: impl Into<Arc<str>>,
        domain: Option<Arc<str>>,
        publish_timeout: Duration,
        publish_messages_per_second: u64,
        publish_bytes_per_second: u64,
    ) -> Self {
        let mut id_gen = IngressIdGenerator::new();
        let mut seed_buf = [0u8; 32];
        let seed_str = id_gen.next_into(&mut seed_buf);
        let mut msg_id_prefix = [0u8; 16];
        msg_id_prefix.copy_from_slice(&seed_str.as_bytes()[..16]);
        Self {
            cert_policy,
            push,
            stream_name: stream_name.into(),
            domain,
            publish_timeout,
            publish_messages_per_second,
            publish_bytes_per_second,
            budget: Arc::new(Mutex::new(PublishBudget::default())),
            msg_id_prefix,
            msg_id_seq: Arc::new(AtomicU64::new(0)),
        }
    }

    pub(crate) fn next_msg_id(&self, out: &mut [u8; 32]) {
        let seq = self.msg_id_seq.fetch_add(1, Ordering::Relaxed);
        out[..16].copy_from_slice(&self.msg_id_prefix);
        for (i, b) in seq.to_be_bytes().into_iter().enumerate() {
            out[16 + i * 2] = HEX_LOWER[(b >> 4) as usize];
            out[16 + i * 2 + 1] = HEX_LOWER[(b & 0x0f) as usize];
        }
    }

    pub(crate) async fn publish_bytes_once(
        &self,
        subject: &str,
        msg_id: &[u8; 32],
        payload: Bytes,
        mut on_reject: impl FnMut(),
        mut on_throttle: impl FnMut(),
    ) -> Result<()> {
        loop {
            let wait = {
                let mut budget = self.budget.lock().unwrap_or_else(|e| e.into_inner());
                budget.admit_limits(
                    payload.len() as u64,
                    self.publish_messages_per_second,
                    self.publish_bytes_per_second,
                    Instant::now(),
                    &mut on_reject,
                )?
            };
            if wait.is_zero() {
                break;
            }
            on_throttle();
            tokio::time::sleep(wait).await;
        }
        if let Some(guard) = &self.cert_policy {
            guard
                .ensure_authorized()
                .map_err(anyhow::Error::from_boxed)?;
        }
        self.push
            .ensure_authorized()
            .map_err(|reason| anyhow::anyhow!("NATS cert policy unauthorized: {reason}"))?;
        self.push
            .publish(
                subject.as_bytes(),
                self.stream_name.as_bytes(),
                self.domain.as_deref().map(str::as_bytes),
                msg_id,
                &[],
                payload,
                self.publish_timeout,
            )
            .await
            .with_context(|| format!("failed publishing message to {subject}"))?;
        Ok(())
    }
}

pub(crate) fn stream_missing(err: &anyhow::Error) -> bool {
    err.chain().any(|cause| {
        if let Some(push_err) = cause.downcast_ref::<PushError>() {
            return push_err.is_stream_missing();
        }
        cause
            .to_string()
            .contains("no stream found for given subject")
    })
}

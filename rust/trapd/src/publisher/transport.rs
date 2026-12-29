// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Production JetStream transport respecting optional mTLS certificate policy,
//! backed by `jetstream-push` on a dedicated `LocalSet` I/O worker.

use anyhow::Result;
use bytes::Bytes;
use jetstream_push::PushClient;
use serviceradar_cert_policy::nats::Guard as CertPolicyGuard;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

/// Transport abstraction so unit tests can drive retries, ordering, and outages.
pub trait BatchTransport: Send + Sync + 'static {
    fn publish(
        &self,
        subject: String,
        msg_id: String,
        payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>>;
}

/// Production JetStream transport respecting optional mTLS certificate policy,
/// backed by `jetstream-push` on a dedicated `LocalSet` I/O worker.
pub struct JetStreamTransport {
    push: PushClient,
    stream: String,
    domain: Option<String>,
    timeout: Duration,
    cert_policy: Option<Arc<CertPolicyGuard>>,
}

impl JetStreamTransport {
    pub fn new(
        push: PushClient,
        stream: impl Into<String>,
        domain: Option<String>,
        timeout: Duration,
        cert_policy: Option<Arc<CertPolicyGuard>>,
    ) -> Self {
        Self {
            push,
            stream: stream.into(),
            domain,
            timeout,
            cert_policy,
        }
    }

    pub(crate) async fn publish_slices(
        &self,
        subject: &[u8],
        msg_id: &[u8],
        payload: Bytes,
    ) -> Result<()> {
        anyhow::ensure!(
            self.cert_policy
                .as_ref()
                .is_none_or(|guard| guard.ensure_authorized().is_ok())
                && self.push.ensure_authorized().is_ok(),
            "NATS peer certificate policy unavailable; trap delivery blocked"
        );
        let extra_headers = [(
            snmp_trap::LOG_SCHEMA_HEADER.as_bytes(),
            snmp_trap::OTLP_NORMALIZED_SCHEMA.as_bytes(),
        )];
        self.push
            .publish(
                subject,
                self.stream.as_bytes(),
                self.domain.as_deref().map(str::as_bytes),
                msg_id,
                &extra_headers,
                payload,
                self.timeout,
            )
            .await
            .map_err(anyhow::Error::from)?;
        Ok(())
    }
}

impl BatchTransport for JetStreamTransport {
    fn publish(
        &self,
        subject: String,
        msg_id: String,
        payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>> {
        Box::pin(async move {
            self.publish_slices(subject.as_bytes(), msg_id.as_bytes(), payload)
                .await
        })
    }
}

//! Verdict emitter — publishes analytic verdicts onto
//! `signals.analytics.predictions.<entity>` over NATS JetStream (task 1.6).
//!
//! The existing `AnalyticsSignals` processor + `pipeline.ex` already route the
//! `signals.analytics.*` prefix into `ocsf_events`, so no new inbound plumbing is
//! needed — verdicts re-enter `StatefulAlertEngine.evaluate_events/1` (the
//! automation loop) and drive the God-View 4-bucket render. Prediction ids are
//! DETERMINISTIC so re-emitting the same verdict is idempotent (the processor
//! dedupes on `event_identity`).

use std::time::Duration;

use bytes::Bytes;
use chrono::Utc;
use jetstream_push::PushClient;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::config::Config;
use crate::error::{CorrelationEngineError, Result};
use crate::nats;
use crate::reasoner::{Classification, Verdict};

/// Root subject for emitted predictions. Per-entity tokens are appended.
const PREDICTION_SUBJECT_ROOT: &str = "signals.analytics.predictions";

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
pub(crate) const WIRE_MSG_ID_LEN: usize = 5 + 64;

/// Publishes verdicts to the prediction subject via `jetstream-push` pinned to
/// a dedicated `LocalSet` I/O thread.
pub struct Emitter {
    push: PushClient,
    stream_name: String,
    domain: Option<String>,
    ack_timeout: Duration,
}

impl Emitter {
    /// Connect a dedicated `LocalSet` `jetstream-push` emitter from engine config.
    pub async fn connect(config: &Config) -> Result<Self> {
        let push = nats::connect_push(config).await?;
        Ok(Self {
            push,
            stream_name: config.nats_stream.clone(),
            domain: config.nats_domain.clone(),
            ack_timeout: Duration::from_millis(config.publish_timeout_ms.max(50)),
        })
    }

    pub(crate) async fn emit_encoded(
        &self,
        verdict: &Verdict,
        subject: &[u8],
        payload: Bytes,
    ) -> Result<()> {
        let mut msg_id_buf = [0u8; WIRE_MSG_ID_LEN];
        let msg_id = verdict_msg_id_into(verdict, &mut msg_id_buf);
        self.push
            .publish(
                subject,
                self.stream_name.as_bytes(),
                self.domain.as_deref().map(str::as_bytes),
                msg_id,
                &[],
                payload,
                self.ack_timeout,
            )
            .await
            .map_err(|e| CorrelationEngineError::Emit(format!("publish/ack: {e}")))?;
        Ok(())
    }

    /// Publish a batch of verdicts, one message per verdict, awaiting each ack.
    pub async fn emit(&self, verdicts: &[Verdict]) -> Result<()> {
        for verdict in verdicts {
            let envelope = build_envelope(verdict);
            let payload = serde_json::to_vec(&envelope)
                .map_err(|e| CorrelationEngineError::Emit(format!("encode: {e}")))?;
            let subject = format!(
                "{PREDICTION_SUBJECT_ROOT}.{}",
                subject_token(&verdict.entity_id)
            );
            self.emit_encoded(verdict, subject.as_bytes(), Bytes::from(payload))
                .await?;
        }
        Ok(())
    }
}

/// Build the OCSF-compatible causal-signal envelope for a verdict. Public for
/// unit testing; mirrors the shape the `CausalSignals` processor normalizes.
pub fn build_envelope(verdict: &Verdict) -> Value {
    let classification = classification_str(verdict.classification);
    let prediction_id = deterministic_prediction_id(verdict);
    json!({
        "schema_version": "1.0",
        "signal_type": "prediction",
        // event_type maps cleanly onto the God-View 4 buckets
        // (root_cause / affected / healthy / unknown).
        "event_type": classification,
        // OCSF severity_id derived from the verdict's 0..=100 predicted severity
        // (raised by per-device risk composition for C5/C7/C10, task 1.5).
        "severity_id": severity_id(verdict.severity),
        "source": {
            "subject": format!("{PREDICTION_SUBJECT_ROOT}.{}", subject_token(&verdict.entity_id)),
            "collector": "correlation-engine",
            "system": "serviceradar"
        },
        "source_identity": { "entity_uid": verdict.entity_id },
        // Deterministic id => idempotent re-emit (processor dedupes on this).
        "event_identity": prediction_id,
        "event_time": Utc::now().to_rfc3339(),
        "routing_correlation": {
            "record_id": verdict.entity_id,
            "topology_keys": [verdict.entity_id]
        },
        "signal_domains": ["causal"],
        "primary_domain": "causal",
        "explainability": {
            "classification": classification,
            "reason": verdict.reason,
            "severity_score": verdict.severity
        },
        "guardrails": {}
    })
}

/// Map a 0..=100 predicted severity onto an OCSF `severity_id`
/// (1 Informational … 6 Fatal).
pub(crate) fn severity_id(severity: u8) -> u8 {
    match severity {
        0..=19 => 1,  // Informational
        20..=39 => 2, // Low
        40..=59 => 3, // Medium
        60..=79 => 4, // High
        80..=99 => 5, // Critical
        _ => 6,       // Fatal
    }
}

/// Stable, restart-independent envelope identity for a verdict.
fn deterministic_prediction_id(verdict: &Verdict) -> String {
    format!(
        "pred:{}:{}",
        verdict.entity_id,
        classification_str(verdict.classification)
    )
}

/// Collision-resistant, ASCII-token JetStream `Nats-Msg-Id` derived from the
/// full logical verdict (`entity_id`, `classification`, `severity`, `reason`)
/// without heap allocation.
pub(crate) fn verdict_msg_id_into<'a>(
    verdict: &Verdict,
    out: &'a mut [u8; WIRE_MSG_ID_LEN],
) -> &'a [u8] {
    let class_bytes = classification_str(verdict.classification).as_bytes();
    let entity_bytes = verdict.entity_id.as_bytes();
    let reason_bytes = verdict.reason.as_bytes();

    let mut hasher = Sha256::new();
    hasher.update((entity_bytes.len() as u64).to_be_bytes());
    hasher.update(entity_bytes);
    hasher.update((class_bytes.len() as u64).to_be_bytes());
    hasher.update(class_bytes);
    hasher.update([verdict.severity]);
    hasher.update((reason_bytes.len() as u64).to_be_bytes());
    hasher.update(reason_bytes);
    let digest = hasher.finalize();

    out[..5].copy_from_slice(b"pred-");
    for (i, b) in digest.iter().enumerate() {
        out[5 + i * 2] = HEX_LOWER[(b >> 4) as usize];
        out[5 + i * 2 + 1] = HEX_LOWER[(b & 0x0f) as usize];
    }
    &out[..]
}

/// Map a classification to its God-View bucket string.
pub(crate) fn classification_str(classification: Classification) -> &'static str {
    match classification {
        Classification::RootCause => "root_cause",
        Classification::Affected => "affected",
        Classification::Healthy => "healthy",
        Classification::Unknown => "unknown",
    }
}

/// Sanitize an entity id into a single NATS subject token (no `.`/space/`*`/`>`).
/// The canonical `sr:`-prefixed id keeps its `:` separators, which are subject-safe.
pub(crate) fn subject_token(entity_id: &str) -> String {
    entity_id.replace(['.', ' ', '*', '>'], "_")
}

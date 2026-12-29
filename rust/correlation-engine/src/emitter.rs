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
use jetstream_push::PublisherConfig;
use serde_json::{Value, json};

use crate::config::Config;
use crate::error::{CorrelationEngineError, Result};
use crate::nats;
use crate::push::PushClient;
use crate::reasoner::{Classification, Verdict};

/// Root subject for emitted predictions. Per-entity tokens are appended.
const PREDICTION_SUBJECT_ROOT: &str = "signals.analytics.predictions";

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

    /// Connect directly with explicit `jetstream-push` configs (used in integration tests).
    pub async fn connect_configs(
        configs: Vec<PublisherConfig>,
        stream_name: impl Into<String>,
        domain: Option<String>,
        ack_timeout: Duration,
    ) -> Result<Self> {
        let push = PushClient::connect(configs)
            .await
            .map_err(|e| CorrelationEngineError::Emit(format!("connect: {e}")))?;
        Ok(Self {
            push,
            stream_name: stream_name.into(),
            domain,
            ack_timeout,
        })
    }

    /// Publish a single pre-encoded verdict payload with zero heap allocations
    /// across the submission + `LocalSet` publisher loop.
    pub async fn emit_raw(&self, subject: &[u8], msg_id: &[u8], payload: Bytes) -> Result<()> {
        self.push
            .publish(
                subject,
                self.stream_name.as_bytes(),
                self.domain.as_deref().map(str::as_bytes),
                msg_id,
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
            let msg_id = deterministic_prediction_id(verdict);
            self.emit_raw(subject.as_bytes(), msg_id.as_bytes(), Bytes::from(payload))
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
fn severity_id(severity: u8) -> u8 {
    match severity {
        0..=19 => 1,  // Informational
        20..=39 => 2, // Low
        40..=59 => 3, // Medium
        60..=79 => 4, // High
        80..=99 => 5, // Critical
        _ => 6,       // Fatal
    }
}

/// Sanitize an entity id into an ASCII-graphic `Nats-Msg-Id` component so
/// ids containing spaces, control characters, or non-ASCII text remain valid.
fn msg_id_token(entity_id: &str) -> String {
    entity_id
        .chars()
        .map(|c| if c.is_ascii_graphic() { c } else { '_' })
        .collect()
}

/// Stable, restart-independent id for a verdict so re-emission is idempotent.
fn deterministic_prediction_id(verdict: &Verdict) -> String {
    format!(
        "pred:{}:{}",
        msg_id_token(&verdict.entity_id),
        classification_str(verdict.classification)
    )
}

/// Map a classification to its God-View bucket string.
fn classification_str(classification: Classification) -> &'static str {
    match classification {
        Classification::RootCause => "root_cause",
        Classification::Affected => "affected",
        Classification::Healthy => "healthy",
        Classification::Unknown => "unknown",
    }
}

/// Sanitize an entity id into a single NATS subject token (no `.`/space/`*`/`>`).
/// The canonical `sr:`-prefixed id keeps its `:` separators, which are subject-safe.
fn subject_token(entity_id: &str) -> String {
    entity_id.replace(['.', ' ', '*', '>'], "_")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::reasoner::{Classification, Verdict};

    fn verdict() -> Verdict {
        Verdict::new(
            "sr:device:abc",
            Classification::RootCause,
            "gateway G unavailable; shared by N devices",
        )
    }

    #[test]
    fn envelope_is_deterministic_and_well_formed() {
        let v = verdict();
        let a = build_envelope(&v);
        let b = build_envelope(&v);

        assert_eq!(a["event_identity"], b["event_identity"]);
        assert_eq!(a["event_identity"], "pred:sr:device:abc:root_cause");
        assert_eq!(a["signal_type"], "prediction");
        assert_eq!(a["event_type"], "root_cause");
        assert_eq!(a["primary_domain"], "causal");
        assert_eq!(a["source_identity"]["entity_uid"], "sr:device:abc");
        assert_eq!(a["explainability"]["reason"], v.reason);
        // RootCause base severity (80) => OCSF severity_id 5 (Critical).
        assert_eq!(a["explainability"]["severity_score"], 80);
        assert_eq!(a["severity_id"], 5);
        assert!(serde_json::to_string(&a).is_ok());
    }

    #[test]
    fn severity_id_buckets_track_predicted_severity() {
        assert_eq!(severity_id(0), 1);
        assert_eq!(severity_id(50), 3);
        assert_eq!(severity_id(80), 5);
        assert_eq!(severity_id(100), 6);
    }

    #[test]
    fn classifications_map_to_god_view_buckets() {
        assert_eq!(classification_str(Classification::RootCause), "root_cause");
        assert_eq!(classification_str(Classification::Affected), "affected");
        assert_eq!(classification_str(Classification::Healthy), "healthy");
        assert_eq!(classification_str(Classification::Unknown), "unknown");
    }

    #[test]
    fn subject_token_sanitizes_unsafe_chars() {
        assert_eq!(subject_token("sr:device:a.b c*d>e"), "sr:device:a_b_c_d_e");
    }

    #[test]
    fn deterministic_prediction_id_sanitizes_spaces_and_control_bytes() {
        let v = Verdict::new(
            "sr:device:edge 01\t\u{00e9}",
            Classification::Affected,
            "synthetic reason",
        );
        let id = deterministic_prediction_id(&v);
        assert_eq!(id, "pred:sr:device:edge_01__:affected");
        assert!(id.bytes().all(|b| b.is_ascii_graphic()));
    }
}

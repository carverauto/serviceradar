//! `correlation-engine` — ServiceRadar's deterministic dependency / expert-reasoning engine.
//!
//! Honest framing: this is NOT causal inference (no SCM, do-calculus, counterfactual,
//! or intervention). It is a deterministic expert system — a fixed set of hand-coded
//! rules (C1–C13) plus topology graph algorithms (centrality / reachability /
//! articulation points / bridges). It is hosted on DeepCausality types (the "causaloids"
//! are largely identity nodes and the graph is queried with plain `ultragraph`
//! algorithms), but the reasoning is rule + dependency-graph logic.
//!
//! OpenSpec change: `add-causal-engine`. This is the single-pod fused V1 service:
//! a [`context_hydrator`] feeds a `Context` from CNPG (via `EmbeddedSrql`), JetStream
//! deltas, and the `signals.state.<table>` app-level state-change feed; a [`reasoner`]
//! evaluates the C1–C13 rules over an `ultragraph` `CsmGraph`; and an [`emitter`]
//! publishes verdicts on `signals.analytics.predictions`, which the `AnalyticsSignals`
//! processor normalizes into `ocsf_events` — re-entering `StatefulAlertEngine` (the
//! automation loop) and the God-View renderer.
//!
//! The crate is scaffolded incrementally; modules carry `TODO(<task>)` markers
//! referencing `openspec/changes/add-causal-engine/tasks.md`.

pub mod config;
pub mod context_hydrator;
pub mod delta;
pub mod domain_model;
pub mod emitter;
pub mod error;
pub mod god_view;
pub mod graph;
pub mod nats;
pub mod reasoner;
pub mod signal_evidence;
pub mod snapshot;
pub mod subscriber;

pub use config::Config;
pub use context_hydrator::{ContextHydrator, ContextStore};
pub use delta::{StateChangeDelta, apply_delta, parse_state_change};
pub use domain_model::{Context, Device, EntityId, Service};
pub use error::{CorrelationEngineError, Result};
pub use reasoner::{Classification, Reasoner, Verdict};

#[cfg(test)]
mod metric_proto_contract_tests {
    use serviceradar_metric_proto::pb::{
        Metric, MetricBatch, MetricKind, MetricPoint, MetricResource, MetricTemporality,
    };

    #[test]
    fn correlation_engine_links_against_canonical_metric_envelope_prost_types() {
        let batch = MetricBatch {
            schema_version: "serviceradar.metric.v1".to_owned(),
            resource: Some(MetricResource {
                agent_id: "agent-1".to_owned(),
                gateway_id: "gateway-1".to_owned(),
                ..Default::default()
            }),
            metrics: vec![Metric {
                name: "ifHCInOctets".to_owned(),
                metric_type: "snmp".to_owned(),
                kind: MetricKind::Sum as i32,
                temporality: MetricTemporality::Cumulative as i32,
                is_monotonic: true,
                points: vec![MetricPoint {
                    value: 128.0,
                    raw_value: "128".to_owned(),
                    observed_at_unix_nano: 1_765_500_000_000_000_000,
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        };

        assert_eq!(batch.schema_version, "serviceradar.metric.v1");
        assert_eq!(batch.resource.as_ref().unwrap().agent_id, "agent-1");
        assert_eq!(batch.metrics[0].kind, MetricKind::Sum as i32);
        assert_eq!(
            batch.metrics[0].temporality,
            MetricTemporality::Cumulative as i32
        );
        assert!(batch.metrics[0].is_monotonic);
        assert_eq!(batch.metrics[0].points[0].raw_value, "128");
    }
}

#[cfg(test)]
mod emitter_and_nats_unit_tests {
    use crate::config::Config;
    use crate::emitter::{
        WIRE_MSG_ID_LEN, build_envelope, classification_str, severity_id, subject_token,
        verdict_msg_id_into,
    };
    use crate::nats;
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
    fn wire_msg_id_distinguishes_verdicts_and_preserves_envelope_identity() {
        let v1 = Verdict::new(
            "sr:device:edge 01",
            Classification::Affected,
            "link A -> B saturated",
        )
        .raise_severity_to(85);
        let v2 = Verdict::new(
            "sr:device:edge 01",
            Classification::Affected,
            "link A -> C saturated",
        )
        .raise_severity_to(90);
        let v3 = Verdict::new(
            "sr:device:edge_01",
            Classification::Affected,
            "link A -> B saturated",
        )
        .raise_severity_to(85);

        assert_eq!(
            build_envelope(&v1)["event_identity"],
            "pred:sr:device:edge 01:affected"
        );
        assert_eq!(
            build_envelope(&v3)["event_identity"],
            "pred:sr:device:edge_01:affected"
        );

        let mut b1 = [0u8; WIRE_MSG_ID_LEN];
        let mut b1_repeat = [0u8; WIRE_MSG_ID_LEN];
        let mut b2 = [0u8; WIRE_MSG_ID_LEN];
        let mut b3 = [0u8; WIRE_MSG_ID_LEN];

        let id1 = verdict_msg_id_into(&v1, &mut b1);
        let id1_repeat = verdict_msg_id_into(&v1, &mut b1_repeat);
        let id2 = verdict_msg_id_into(&v2, &mut b2);
        let id3 = verdict_msg_id_into(&v3, &mut b3);

        assert_eq!(id1, id1_repeat);
        assert_ne!(id1, id2);
        assert_ne!(id1, id3);
        assert!(id1.iter().all(|b| b.is_ascii_graphic()));
        assert!(id2.iter().all(|b| b.is_ascii_graphic()));
        assert!(id3.iter().all(|b| b.is_ascii_graphic()));
    }

    #[tokio::test]
    async fn connect_applies_configured_credentials_file() {
        let cfg = Config {
            cnpg_host: "localhost".into(),
            cnpg_port: 5432,
            nats_url: "nats://127.0.0.1:1".into(),
            nats_stream: "analytics_predictions".into(),
            nats_domain: None,
            nats_creds_file: Some("/nonexistent/synthetic/correlation.creds".into()),
            nats_ca_file: None,
            nats_cert_file: None,
            nats_key_file: None,
            nats_cert_policy_file: None,
            nats_cert_policy_local_leaf_file: None,
            publish_timeout_ms: 1000,
            tick_interval_ms: 5000,
            refresh_interval_ms: 30000,
            snapshot_path: "/tmp/synthetic".into(),
            operator_rule_ttl_ms: 0,
        };
        let err = nats::connect(&cfg)
            .await
            .err()
            .expect("expected credentials load error");
        assert!(
            err.to_string()
                .contains("creds /nonexistent/synthetic/correlation.creds"),
            "unexpected error: {err}"
        );
    }
}

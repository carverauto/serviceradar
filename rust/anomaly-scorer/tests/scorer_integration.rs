// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! End-to-end synthetic contract tests for `serviceradar-anomaly-scorer`:
//! - `MetricBatch` -> counter rate normalization -> `10s` slot aggregation ->
//!   confirmed spike/drift verdict -> OTLP `KeyValueList` -> verified directly
//!   against `telemetry-writer`'s `edge_prediction.rs` transform
//! - `gnmi.interface.mtu` and `gnmi.collector.*` exclusions before allocation
//! - `AnomalyConfigSnapshot` hot-reload and kill switches
//! - `max_series` cap + `2h` stale eviction
//! - atomic per-block checkpoint round-trip + `6h` staleness bound
//! - deterministic dual-replica 128-block ownership balance.

use std::collections::BTreeMap;

use prost::Message as _;
use serde_json::Value;
use serviceradar_anomaly_engine::engine::{AnomalyTransition, STATE_EVICTION_MAX_AGE_NS};
use serviceradar_anomaly_scorer::{
    COLLECTOR_NAME, DEFAULT_CHECKPOINT_MAX_AGE_NS, VERDICT_SOURCE_DRIFT, VERDICT_SOURCE_SPIKE,
    checkpoint::{load_block_checkpoint, save_block_checkpoint},
    config::{ResolvedRuntimeConfig, ScorerConfig},
    leases::balance_blocks,
    scorer::ScorerBlockState,
    subject::{block_for_device, gnmi_block_filter},
};
use serviceradar_metric_proto::pb::{
    Metric, MetricBatch, MetricKind, MetricPoint, MetricResource, MetricTemporality, StringMapEntry,
};
use serviceradar_telemetry_proto::state_input::Payload;
use serviceradar_telemetry_writer::{
    arena::ScratchArena,
    transforms::{
        MessageView, TransformContext, TransformOutcome, TransformOutputs,
        control_signals::transform_analytics_signals,
    },
};
use snapshot_client::{AnomalyConfigSnapshot, AnomalyMetricClassConfig, SnapshotRegistry};

const BASE_NS: u64 = 1_767_000_000_000_000_000;
const SEC_NS: u64 = 1_000_000_000;
const SYNTHETIC_DEVICE: &str = "switch-core-01";
const SYNTHETIC_IP: &str = "192.0.2.10";
const SYNTHETIC_IFACE: &str = "Ethernet1/1";

fn gnmi_resource() -> MetricResource {
    MetricResource {
        device_id: SYNTHETIC_DEVICE.to_owned(),
        host_ip: SYNTHETIC_IP.to_owned(),
        partition: "default".to_owned(),
        ..Default::default()
    }
}

fn gnmi_counter_batch(name: &str, iface: &str, raw_value: u64, ts_ns: u64) -> MetricBatch {
    MetricBatch {
        resource: Some(gnmi_resource()),
        metrics: vec![Metric {
            name: name.to_owned(),
            metric_type: "gnmi".to_owned(),
            unit: "By".to_owned(),
            kind: MetricKind::Sum as i32,
            temporality: MetricTemporality::Cumulative as i32,
            is_monotonic: true,
            counter_width: 64,
            points: vec![MetricPoint {
                observed_at_unix_nano: ts_ns,
                start_time_unix_nano: BASE_NS,
                raw_value: raw_value.to_string(),
                value: raw_value as f64,
                if_index: 0,
                attributes: vec![StringMapEntry {
                    key: "interface".to_owned(),
                    value: iface.to_owned(),
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn gnmi_gauge_batch(name: &str, iface: &str, value: f64, ts_ns: u64) -> MetricBatch {
    MetricBatch {
        resource: Some(gnmi_resource()),
        metrics: vec![Metric {
            name: name.to_owned(),
            metric_type: "gnmi".to_owned(),
            unit: "1".to_owned(),
            kind: MetricKind::Gauge as i32,
            temporality: MetricTemporality::Unspecified as i32,
            is_monotonic: false,
            points: vec![MetricPoint {
                observed_at_unix_nano: ts_ns,
                value,
                if_index: 0,
                attributes: vec![StringMapEntry {
                    key: "interface".to_owned(),
                    value: iface.to_owned(),
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn parse_with_edge_prediction(subject: &str, payload: &[u8]) -> (TransformOutcome, Value) {
    let snapshots = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = Vec::new();
    let mut outputs = TransformOutputs::default();
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: Some("msg-1"),
        stream: "analytics_predictions",
        stream_seq: 1,
        ingest_identity: "anomaly_scorer",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: (BASE_NS / 1_000) as i64,
    };
    let outcome = transform_analytics_signals(&msg, &ctx, &mut arena, &mut sinks, &mut outputs)
        .expect("edge_prediction.rs transform must not error");
    assert_eq!(
        outputs.state_inputs.len(),
        1,
        "expected 1 prediction state input"
    );
    let Some(Payload::AnalyticsPredictionInput(pred)) = outputs.state_inputs[0].payload.as_ref()
    else {
        panic!("expected AnalyticsPredictionInput");
    };
    let json: Value = serde_json::from_str(&pred.payload_json).expect("valid projected JSON");
    (outcome, json)
}

#[test]
fn metric_batch_rate_slot_aggregation_emits_edge_prediction_compatible_spike() {
    let block_id = block_for_device(SYNTHETIC_DEVICE);
    assert_eq!(
        gnmi_block_filter(block_id),
        format!("metrics.v1.b{block_id:03}.gnmi.>")
    );

    let scorer_cfg = ScorerConfig::default();
    let runtime = ResolvedRuntimeConfig::from_defaults(&scorer_cfg);
    assert_eq!(runtime.gnmi_evaluation_interval_ns, 10 * SEC_NS);
    let mut state = ScorerBlockState::new(block_id, runtime);

    // Feed 1s-resolution cumulative octet counters across 35 ten-second slots at
    // ~1 MiB/s (with mild jitter), then inject a sustained spike to ~10 MiB/s.
    let mut octets: u64 = 1_000_000;
    let mut t = BASE_NS;
    let mut opened = None;

    for slot in 0..50u64 {
        let rate_bytes_per_sec: u64 = if slot < 35 {
            1_000_000 + (slot % 5) * 25_000
        } else {
            12_000_000
        };
        // Two 5s samples per 10s slot verify slot aggregation collapses sub-10s input.
        for _ in 0..2 {
            t += 5 * SEC_NS;
            octets += rate_bytes_per_sec * 5;
            let bytes = gnmi_counter_batch("gnmi.interface.in_octets", SYNTHETIC_IFACE, octets, t)
                .encode_to_vec();
            let (signals, summary) = state.score_batch_bytes(&bytes);
            assert!(summary.decoded);
            if let Some(sig) = signals
                .into_iter()
                .find(|s| s.transition == AnomalyTransition::Open)
            {
                opened = Some(sig);
            }
        }
    }

    let sig = opened.expect("expected confirmed jetstream-spike Open verdict");
    assert_eq!(sig.verdict_source, VERDICT_SOURCE_SPIKE);
    assert!(
        sig.subject.starts_with(&format!(
            "signals.analytics.predictions.v1.b{block_id:03}.edge."
        )),
        "unexpected subject: {}",
        sig.subject
    );

    let (outcome, json) = parse_with_edge_prediction(&sig.subject, &sig.payload_otlp);
    assert_eq!(outcome, TransformOutcome::Stored);
    assert_eq!(json["class_uid"], 2004);
    assert_eq!(json["signal_type"], "prediction");
    assert_eq!(json["collector"], COLLECTOR_NAME);
    assert_eq!(json["verdict_source"], VERDICT_SOURCE_SPIKE);
    assert_eq!(json["source_identity"]["if_index"], 0);
    assert_eq!(json["source_identity"]["interface_name"], SYNTHETIC_IFACE);
    assert_eq!(json["anomaly"]["interface_name"], SYNTHETIC_IFACE);
    assert_eq!(
        json["source_identity"]["tags"]["interface"],
        SYNTHETIC_IFACE
    );
    assert_eq!(
        json["source_identity"]["metric_name"],
        "gnmi.interface.in_octets"
    );
}

#[test]
fn cusum_drift_signal_parses_cleanly_through_edge_prediction() {
    let block_id = block_for_device(SYNTHETIC_DEVICE);
    let scorer_cfg = ScorerConfig::default();
    let mut overrides = BTreeMap::new();
    overrides.insert(
        "interface".to_owned(),
        AnomalyMetricClassConfig {
            enabled: Some(true),
            drift_mode: Some("always".to_owned()),
            ..Default::default()
        },
    );
    let snap = AnomalyConfigSnapshot {
        window_size: Some(60),
        min_samples: Some(20),
        drift_anchor_min_samples: Some(20),
        cusum_k: Some(0.5),
        cusum_h: Some(4.0),
        h_confirm_mult: Some(1.0),
        drift_min_effect: Some(1.5),
        gnmi_evaluation_interval_secs: Some(10),
        metric_class_overrides: overrides,
        ..Default::default()
    };
    let runtime = ResolvedRuntimeConfig::from_snapshot(&scorer_cfg, &snap);
    let mut state = ScorerBlockState::new(block_id, runtime);

    let mut octets: u64 = 1_000_000;
    let mut t = BASE_NS;
    let mut drift_sig = None;
    for slot in 0..90u64 {
        // Stable baseline around 2.0 MB/s with +/- 50 KB/s jitter, then a
        // persistent +2.1x shift (~2.6 sigma, below 3.5 sigma spike threshold).
        let rate: u64 = if slot < 45 {
            2_000_000 + (slot % 2) * 100_000
        } else {
            4_200_000
        };
        t += 10 * SEC_NS;
        octets += rate * 10;
        let (signals, _) = state.score_batch(&gnmi_counter_batch(
            "gnmi.interface.out_octets",
            SYNTHETIC_IFACE,
            octets,
            t,
        ));
        if let Some(sig) = signals
            .into_iter()
            .find(|s| s.verdict_source == VERDICT_SOURCE_DRIFT)
        {
            drift_sig = Some(sig);
            break;
        }
    }

    let sig = drift_sig.expect("expected jetstream-drift verdict under DriftMode::Always");
    let (outcome, json) = parse_with_edge_prediction(&sig.subject, &sig.payload_otlp);
    assert_eq!(outcome, TransformOutcome::Stored);
    assert_eq!(json["verdict_source"], VERDICT_SOURCE_DRIFT);
    assert_eq!(json["detector_method"], "cusum_drift");
    assert_eq!(json["collector"], COLLECTOR_NAME);
    assert_eq!(json["source_identity"]["if_index"], 0);
    assert_eq!(json["anomaly"]["interface_name"], SYNTHETIC_IFACE);
}

#[test]
fn exclusions_skip_mtu_and_collector_metrics_before_state_allocation() {
    let scorer_cfg = ScorerConfig::default();
    let mut state = ScorerBlockState::new(0, ResolvedRuntimeConfig::from_defaults(&scorer_cfg));

    for metric_name in [
        "gnmi.interface.mtu",
        "gnmi.collector.active_sessions",
        "gnmi.collector.publish_queue_depth",
        "gnmi.collector.reconnects",
        "gnmi.collector.dropped_points",
        "gnmi.collector.gap_events",
        "gnmi.collector.puback_latency_ns",
    ] {
        let (_, summary) = state.score_batch(&gnmi_gauge_batch(
            metric_name,
            SYNTHETIC_IFACE,
            42.0,
            BASE_NS,
        ));
        assert_eq!(summary.scored_points, 0, "{metric_name} must not be scored");
        assert_eq!(
            summary.excluded_points, 1,
            "{metric_name} must be counted excluded"
        );
    }

    assert_eq!(state.engine.series_count(), 0);
    assert_eq!(state.engine.counter_count(), 0);
    assert_eq!(state.excluded_points_total, 7);
}

#[test]
fn snapshot_hot_reload_toggles_interface_class_denylist_and_eval_interval() {
    let scorer_cfg = ScorerConfig::default();
    let mut state = ScorerBlockState::new(1, ResolvedRuntimeConfig::from_defaults(&scorer_cfg));

    // Seed one warm series entry.
    state.score_batch(&gnmi_counter_batch(
        "gnmi.interface.in_octets",
        SYNTHETIC_IFACE,
        1_000,
        BASE_NS,
    ));
    state.score_batch(&gnmi_counter_batch(
        "gnmi.interface.in_octets",
        SYNTHETIC_IFACE,
        2_000,
        BASE_NS + 10 * SEC_NS,
    ));
    assert_eq!(state.engine.series_count(), 1);

    // Hot-reload disabling `"interface"` preserves state while halting scoring.
    let mut overrides = BTreeMap::new();
    overrides.insert(
        "interface".to_owned(),
        AnomalyMetricClassConfig {
            enabled: Some(false),
            ..Default::default()
        },
    );
    let disable_iface = AnomalyConfigSnapshot {
        gnmi_evaluation_interval_secs: Some(20),
        metric_denylist: Some(vec!["gnmi.interface.in_errors".to_owned()]),
        metric_class_overrides: overrides,
        ..Default::default()
    };
    state.apply_runtime_config(ResolvedRuntimeConfig::from_snapshot(
        &scorer_cfg,
        &disable_iface,
    ));
    assert_eq!(state.runtime.gnmi_evaluation_interval_ns, 20 * SEC_NS);
    let (_, summary) = state.score_batch(&gnmi_counter_batch(
        "gnmi.interface.in_octets",
        SYNTHETIC_IFACE,
        5_000,
        BASE_NS + 20 * SEC_NS,
    ));
    assert_eq!(summary.scored_points, 0);
    assert_eq!(summary.excluded_points, 1);
    assert_eq!(
        state.engine.series_count(),
        1,
        "warm window preserved across hot-reload"
    );

    // Global kill switch stops scoring immediately.
    let kill = AnomalyConfigSnapshot {
        scorer_enabled: Some(false),
        ..Default::default()
    };
    state.apply_runtime_config(ResolvedRuntimeConfig::from_snapshot(&scorer_cfg, &kill));
    let (_, summary) = state.score_batch(&gnmi_counter_batch(
        "gnmi.interface.in_octets",
        SYNTHETIC_IFACE,
        9_000,
        BASE_NS + 30 * SEC_NS,
    ));
    assert_eq!(summary.scored_points, 0);
}

#[test]
fn max_series_evicts_stale_entries_and_counts_drops_at_capacity() {
    let scorer_cfg = ScorerConfig {
        max_series: 2,
        ..Default::default()
    };
    let mut state = ScorerBlockState::new(0, ResolvedRuntimeConfig::from_defaults(&scorer_cfg));

    // Seed two active series at BASE_NS.
    for iface in ["Ethernet1/1", "Ethernet1/2"] {
        state.score_batch(&gnmi_gauge_batch(
            "gnmi.qos.buffer_watermark",
            iface,
            10.0,
            BASE_NS,
        ));
    }
    assert_eq!(state.engine.series_count(), 2);

    // Third fresh series at same timestamp must be dropped at capacity.
    let (_, summary) = state.score_batch(&gnmi_gauge_batch(
        "gnmi.qos.buffer_watermark",
        "Ethernet1/3",
        10.0,
        BASE_NS + 10 * SEC_NS,
    ));
    assert_eq!(summary.dropped_at_capacity, 1);
    assert_eq!(state.engine.series_count(), 2);

    // After > 2h, stale eviction frees slots and admits Ethernet1/3.
    let after_eviction = BASE_NS + STATE_EVICTION_MAX_AGE_NS + 60 * SEC_NS;
    let (_, summary) = state.score_batch(&gnmi_gauge_batch(
        "gnmi.qos.buffer_watermark",
        "Ethernet1/3",
        10.0,
        after_eviction,
    ));
    assert_eq!(summary.dropped_at_capacity, 0);
    assert!(summary.evicted_series >= 1);
    assert_eq!(state.engine.series_count(), 1);
}

#[test]
fn per_block_checkpoint_round_trips_fresh_state_and_expires_stale_entries() {
    let dir = tempfile::tempdir().expect("tempdir");
    let block_id = 7;
    let scorer_cfg = ScorerConfig::default();
    let mut state =
        ScorerBlockState::new(block_id, ResolvedRuntimeConfig::from_defaults(&scorer_cfg));

    // Fresh series at BASE_NS + 5h, stale series at BASE_NS.
    state.score_batch(&gnmi_gauge_batch(
        "gnmi.qos.buffer_watermark",
        "Ethernet1/1",
        25.0,
        BASE_NS,
    ));
    let fresh_ts = BASE_NS + 5 * 3600 * SEC_NS;
    state.score_batch(&gnmi_gauge_batch(
        "gnmi.qos.buffer_watermark",
        "Ethernet1/2",
        30.0,
        fresh_ts,
    ));
    save_block_checkpoint(dir.path(), block_id, &state.engine).expect("save checkpoint");

    // Restore at BASE_NS + 7h: Ethernet1/1 is 7h old (> 6h -> expired), Ethernet1/2 is 2h old (kept).
    let now_ns = BASE_NS + 7 * 3600 * SEC_NS;
    let mut restored =
        ScorerBlockState::new(block_id, ResolvedRuntimeConfig::from_defaults(&scorer_cfg));
    let count = load_block_checkpoint(
        dir.path(),
        block_id,
        &mut restored.engine,
        now_ns,
        DEFAULT_CHECKPOINT_MAX_AGE_NS,
    );
    assert_eq!(count, 1);
    assert_eq!(restored.engine.series_count(), 1);
}

#[test]
fn dual_replica_balance_partitions_all_128_blocks_disjointly() {
    let all_blocks: Vec<u16> = (0..128).collect();
    let r1 = hex::encode("replica-a");
    let r2 = hex::encode("replica-b");
    let active = vec![(r1.clone(), u128::MAX), (r2.clone(), u128::MAX)];

    let owned_a = balance_blocks(&all_blocks, &r1, &active);
    let owned_b = balance_blocks(&all_blocks, &r2, &active);

    assert_eq!(owned_a.len(), 64);
    assert_eq!(owned_b.len(), 64);
    assert!(owned_a.iter().all(|b| !owned_b.contains(b)));
}

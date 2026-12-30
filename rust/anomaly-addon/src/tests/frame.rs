// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use addon_sdk::HealthStatus;
use addon_sdk::metric_pb::{Metric, MetricBatch, MetricPoint, MetricResource};
use addon_sdk::pb::MetricFeedFrame;
use prost::Message;
use tokio::sync::broadcast;

use super::support::{
    assert_no_batch, metric_feed_frame, metric_feed_frame_from_batch, process_anomaly_value,
    recv_single_event, sysmon_cpu_core_batch, sysmon_cpu_debug_spike_batch,
    sysmon_cpu_multi_core_batch, telemetry_drop_counters,
};
use crate::engine::{DetectorEngine, EngineConfig, MetricClassOverride};
use crate::frame::process_frame;
use crate::health::{EngineHealthSnapshot, ScoringHealth};
use serviceradar_anomaly_engine::identity::safe_component;

fn tag_component(key: &str, value: &str) -> String {
    safe_component(&format!("tag_{}", hex::encode(key.as_bytes())), value)
}

fn multi_series_custom_batch(values: &[(&str, f64)], observed_at_unix_nano: u64) -> MetricBatch {
    MetricBatch {
        resource: Some(MetricResource {
            agent_id: "agent-a".to_string(),
            host_id: "host-a".to_string(),
            device_id: "device-a".to_string(),
            partition: "demo".to_string(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "custom.value".to_string(),
            metric_type: "custom".to_string(),
            points: values
                .iter()
                .map(|(series, value)| MetricPoint {
                    value: *value,
                    observed_at_unix_nano,
                    series_identity_hint: (*series).to_string(),
                    ..Default::default()
                })
                .collect(),
            ..Default::default()
        }],
        ..Default::default()
    }
}

#[tokio::test]
async fn process_frame_reports_capacity_shed_once_per_frame() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        max_series: 1,
        min_samples: 1,
        confirm_slots: 1,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(4);
    let batch = MetricBatch {
        resource: Some(MetricResource {
            agent_id: "agent-a".to_string(),
            host_id: "host-a".to_string(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "cpu.usage_percent".to_string(),
            metric_type: "sysmon.cpu".to_string(),
            points: vec![
                MetricPoint {
                    value: 10.0,
                    observed_at_unix_nano: 1,
                    series_identity_hint: "series-a".to_string(),
                    ..Default::default()
                },
                MetricPoint {
                    value: 20.0,
                    observed_at_unix_nano: 2,
                    series_identity_hint: "series-b".to_string(),
                    ..Default::default()
                },
                MetricPoint {
                    value: 30.0,
                    observed_at_unix_nano: 3,
                    series_identity_hint: "series-c".to_string(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        }],
        ..Default::default()
    };
    let frame = MetricFeedFrame {
        feed_id: 7,
        source: None,
        payload: batch.encode_to_vec(),
    };

    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;

    let sent = rx.recv().await.expect("telemetry batch");
    assert_eq!(sent.records.len(), 1);
    let event: serde_json::Value = addon_sdk::ocsf::decode(&sent.records[0].payload).unwrap();
    assert_eq!(event["status_code"], "anomaly_capacity_shed");
    assert_eq!(event["unmapped"]["dropped_series_delta"], 2);
    assert_eq!(event["unmapped"]["feed_id"], 7);
    let engine_snapshot = {
        let engine = engine.lock().expect("engine");
        EngineHealthSnapshot {
            tracked_series: engine.series_count(),
            tracked_counters: 0,
            max_series: 1,
            dropped_total: engine.dropped_at_capacity,
            drift_inactive_no_baseline_total: engine.drift_inactive_no_baseline,
            clamped_samples_total: engine.clamped_samples,
        }
    };
    let health = scoring_health
        .lock()
        .expect("health")
        .health_summary(engine_snapshot);
    assert_eq!(health.status, HealthStatus::Degraded);
    assert!(health.detail.contains("state=capacity_shed"));
    assert_eq!(event["unmapped"]["tracked_counters"], 0);
    assert_eq!(engine.lock().unwrap().dropped_at_capacity, 2);
}

#[tokio::test]
async fn poisoned_engine_mutex_recovers_before_scoring() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        max_series: 7,
        ..EngineConfig::default()
    })));
    let poison_engine = engine.clone();

    let hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(|_| {}));
    let result = std::panic::catch_unwind(move || {
        let _guard = poison_engine.lock().expect("lock before poison");
        panic!("poison engine mutex");
    });
    std::panic::set_hook(hook);
    assert!(result.is_err());
    assert!(engine.lock().is_err(), "test must poison the engine mutex");

    let (tx, _rx) = broadcast::channel(4);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &metric_feed_frame(1, 100.0),
    )
    .await;

    let guard = engine.lock().expect("process_frame clears engine poison");
    assert_eq!(guard.series_count(), 1);
    assert_eq!(guard.max_series(), 7);
}

#[tokio::test]
async fn process_frame_counts_telemetry_without_subscriber() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, _) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();

    for ts in 1..=20 {
        process_anomaly_value(&engine, &tx, &telemetry_drops, 100.0, ts).await;
    }
    assert_eq!(telemetry_drops.snapshot().no_subscriber_batches, 0);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 21).await;
    assert_eq!(telemetry_drops.snapshot().no_subscriber_batches, 0);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 22).await;
    assert_eq!(telemetry_drops.snapshot().no_subscriber_batches, 1);
}

#[tokio::test]
async fn snmp_points_without_target_identity_are_not_scored_on_the_agent_series() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 10,
        min_samples: 1,
        n_sigma: 1.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let batch = MetricBatch {
        resource: Some(MetricResource {
            agent_id: "agent-dusk01".to_string(),
            host_id: "dusk01".to_string(),
            partition: "demo".to_string(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "ifHCInOctets".to_string(),
            metric_type: "snmp.interface".to_string(),
            points: vec![MetricPoint {
                value: 10_000.0,
                observed_at_unix_nano: 1_812_456_000_000_000_000,
                if_index: 6,
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    };

    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &metric_feed_frame_from_batch(42, batch),
    )
    .await;

    assert_no_batch(&mut rx);
    assert_eq!(engine.lock().unwrap().series_count(), 0);
}

#[tokio::test]
async fn metric_denylist_skips_cpu_frequency() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig::default())));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let batch = MetricBatch {
        resource: Some(MetricResource {
            agent_id: "agent-a".to_string(),
            host_id: "host-a".to_string(),
            device_id: "device-a".to_string(),
            partition: "demo".to_string(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "cpu.frequency_hz".to_string(),
            metric_type: "sysmon.cpu".to_string(),
            points: vec![MetricPoint {
                value: 1_000_000_000.0,
                observed_at_unix_nano: 1,
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    };

    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &metric_feed_frame_from_batch(43, batch),
    )
    .await;

    assert_no_batch(&mut rx);
    assert_eq!(engine.lock().unwrap().series_count(), 0);
    assert_eq!(scoring_health.lock().unwrap().scored_samples, 0);
}

#[tokio::test]
async fn metric_class_disabled_skips_cpu_scoring_and_state() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 10,
        min_samples: 1,
        n_sigma: 1.0,
        confirm_slots: 1,
        max_series: 10,
        metric_class_overrides: HashMap::from([(
            "cpu".to_string(),
            MetricClassOverride {
                enabled: Some(false),
                ..MetricClassOverride::default()
            },
        )]),
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));

    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &metric_feed_frame_from_batch(44, sysmon_cpu_core_batch(1, 95.0, 44)),
    )
    .await;

    assert_no_batch(&mut rx);
    assert_eq!(engine.lock().unwrap().series_count(), 0);
    assert_eq!(scoring_health.lock().unwrap().scored_samples, 0);
}

#[tokio::test]
async fn snmp_points_with_canonical_polled_device_are_scored_without_target_ip() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 10,
        min_samples: 1,
        n_sigma: 1.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let batch = MetricBatch {
        resource: Some(MetricResource {
            agent_id: "agent-dusk01".to_string(),
            host_id: "dusk01".to_string(),
            device_id: "sr:farm01".to_string(),
            partition: "demo".to_string(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "ifHCInOctets".to_string(),
            metric_type: "snmp.interface".to_string(),
            points: vec![MetricPoint {
                value: 10_000.0,
                observed_at_unix_nano: 1_812_456_000_000_000_000,
                if_index: 6,
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    };

    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &metric_feed_frame_from_batch(43, batch),
    )
    .await;

    assert_no_batch(&mut rx);
    assert_eq!(engine.lock().unwrap().series_count(), 1);
}

#[tokio::test]
async fn process_frame_emits_only_anomaly_open_and_clear_transitions() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();

    for ts in 1..=20 {
        process_anomaly_value(&engine, &tx, &telemetry_drops, 100.0, ts).await;
    }
    assert_no_batch(&mut rx);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 21).await;
    assert_no_batch(&mut rx);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 22).await;
    let open = recv_single_event(&mut rx);
    assert_eq!(open["status"], "open");
    assert_eq!(open["anomaly"]["state"], "anomaly_open");
    assert_eq!(open["anomaly"]["detector_state"], "anomalous");
    assert_eq!(open["anomaly"]["episode_started_at_unix_nano"], 21);
    assert_eq!(open["anomaly"]["episode_ended_at_unix_nano"], 22);
    assert_eq!(open["anomaly"]["episode_peak_value"], 1000.0);
    assert_eq!(open["anomaly"]["episode_peak_at_unix_nano"], 21);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 23).await;
    assert_no_batch(&mut rx);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 100.0, 24).await;
    assert_no_batch(&mut rx);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 100.0, 25).await;
    let clear = recv_single_event(&mut rx);
    assert_eq!(clear["status"], "inactive");
    assert_eq!(clear["anomaly"]["state"], "anomaly_clear");
    assert_eq!(clear["anomaly"]["detector_state"], "clean");
    assert_eq!(clear["anomaly"]["episode_started_at_unix_nano"], 21);
    assert_eq!(clear["anomaly"]["episode_ended_at_unix_nano"], 25);
    assert_eq!(clear["anomaly"]["episode_peak_value"], 1000.0);
    assert_eq!(clear["anomaly"]["episode_peak_at_unix_nano"], 21);
    assert!(
        !clear["message"]
            .as_str()
            .unwrap_or_default()
            .contains("pending_anomaly")
    );
}

#[tokio::test]
async fn process_frame_flap_reopen_bypasses_the_open_cooldown() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        emission_cooldown_secs: 300,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();

    for ts in 1..=8 {
        process_anomaly_value(&engine, &tx, &telemetry_drops, 100.0, ts).await;
    }
    assert_no_batch(&mut rx);

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 9).await;
    let open = recv_single_event(&mut rx);
    assert_eq!(open["transition"], "open");

    process_anomaly_value(&engine, &tx, &telemetry_drops, 100.0, 10).await;
    let clear = recv_single_event(&mut rx);
    assert_eq!(clear["transition"], "clear");

    process_anomaly_value(&engine, &tx, &telemetry_drops, 1_000.0, 11).await;
    let reopened = recv_single_event(&mut rx);
    assert_eq!(reopened["transition"], "update");
    assert_eq!(reopened["anomaly"]["state"], "anomaly_update");
    assert_eq!(reopened["anomaly"]["update_reason"], "flapping");
}

mod budget;
mod cpu;

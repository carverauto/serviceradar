// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::hint::black_box;
use std::path::Path;
use std::time::Duration;

use criterion::Criterion;
use prost::Message;
use serviceradar_metric_proto::{
    IngestIdentity, Metric, MetricBatch, MetricKind, MetricPoint, MetricResource, MetricValueType,
    StringMapEntry,
};
use serviceradar_telemetry_proto::partition::BLOCK_COUNT;
use snapshot_client::SnapshotRegistry;

use crate::transforms::logs::tests::{msg, ndjson_sinks, rows};
use crate::transforms::logs::wire::StackStr;
use crate::transforms::{TransformContext, TransformOutcome, TransformOutputs, metrics};
use crate::worker::routing::{delivery_dataset, logical_subject};
use crate::{DatasetId, ScratchArena, TableId};

// Same device and physical block as the scoped collector bootstrap test.
const SUBJECT: &str = "metrics.v1.b107.gnmi.ZGVmYXVsdA.cG9vbC1jb3JlLTAx.c3I6c3ludGhldGlj";

fn mtu_batch() -> Vec<u8> {
    const SCHEMA: &str = "serviceradar.metric.v1";
    MetricBatch {
        schema_version: SCHEMA.into(),
        resource: Some(MetricResource {
            partition: "default".into(),
            device_id: "sr:synthetic".into(),
            ..Default::default()
        }),
        ingest_identity: Some(IngestIdentity {
            source: "gnmi".into(),
            payload_kind: SCHEMA.into(),
            producer_id: "pool-core-01".into(),
            producer_kind: "collector".into(),
            ..Default::default()
        }),
        metrics: vec![Metric {
            name: "gnmi.interface.mtu".into(),
            metric_type: "gnmi".into(),
            kind: MetricKind::Gauge as i32,
            unit: "By".into(),
            points: vec![MetricPoint {
                observed_at_unix_nano: 1_800_000_000_000_000_000,
                value: 1500.0,
                raw_value: "1500".into(),
                raw_value_type: MetricValueType::Uint64 as i32,
                attributes: vec![StringMapEntry {
                    key: "interface".into(),
                    value: "Ethernet1".into(),
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
        ..Default::default()
    }
    .encode_to_vec()
}

#[test]
fn routed_gnmi_metric_stores_only_on_its_device_block() {
    let bytes = mtu_batch();
    let ctx = TransformContext {
        snapshots: &SnapshotRegistry::new(),
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let wrong_block = SUBJECT.replace("b107.", "b106.");
    for raw in [SUBJECT, wrong_block.as_str()] {
        let mut scratch = StackStr::new();
        let subject = logical_subject(raw, &mut scratch);
        assert_eq!(
            delivery_dataset(DatasetId::Metrics, raw, &subject, None, None, 0, None),
            Ok(DatasetId::Metrics)
        );
        let mut sinks = ndjson_sinks();
        let outcome = metrics::transform(
            &msg(&subject, &bytes),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap();
        let stored = rows(&sinks, TableId::TimeseriesMetrics);
        if raw == SUBJECT {
            assert_eq!(outcome, TransformOutcome::Stored);
            assert_eq!(stored.len(), 1);
            assert_eq!(stored[0]["device_id"], "sr:synthetic");
            assert_eq!(stored[0]["metric_name"], "gnmi.interface.mtu");
            assert_eq!(stored[0]["value"].as_f64(), Some(1500.0));
        } else {
            assert!(
                matches!(outcome, TransformOutcome::DeadLetter { reason, .. }
                if reason == "gnmi_block_mismatch")
            );
            assert!(stored.is_empty());
        }
    }
}

#[hegel::test]
fn only_gnmi_metrics_keep_their_physical_route(tc: hegel::TestCase) {
    use hegel::generators as gs;
    let block = tc.draw(gs::integers::<u8>().max_value(BLOCK_COUNT - 1));
    let id = tc.draw(gs::integers::<u64>());
    let raw = format!("metrics.v1.b{block:03}.gnmi.a.b.{id}");
    let mut scratch = StackStr::new();
    let kept = logical_subject(&raw, &mut scratch);
    assert_eq!(kept, raw);
    assert_eq!(kept.as_ptr(), raw.as_ptr());

    for (family, kind) in [
        ("metrics", "gnmi_extra"),
        ("metrics", "snmp"),
        ("events", "gnmi"),
    ] {
        let mut scratch = StackStr::new();
        let raw = format!("{family}.v1.b{block:03}.{kind}.{id}");
        assert_eq!(
            logical_subject(&raw, &mut scratch),
            format!("{family}.{kind}.{id}")
        );
    }
}

#[test]
#[ignore = "run with //rust/telemetry-writer:gnmi_metric_route_bench"]
fn bench_gnmi_metric_route() {
    let mut c = Criterion::default()
        .warm_up_time(Duration::from_millis(500))
        .measurement_time(Duration::from_secs(1))
        .sample_size(30);
    if let Ok(dir) = std::env::var("TEST_TMPDIR") {
        c = c.output_directory(&Path::new(&dir).join("criterion"));
    }
    for (name, route) in [("gnmi", SUBJECT), ("snmp", "metrics.v1.b107.snmp.poll")] {
        c.bench_function(&format!("metric_subject/{name}"), |b| {
            b.iter(|| {
                let mut scratch = StackStr::new();
                black_box(logical_subject(black_box(route), &mut scratch));
            });
        });
    }
    c.final_summary();
}

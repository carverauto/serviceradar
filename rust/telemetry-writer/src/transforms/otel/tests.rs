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

//! Regression tests for the OTel metrics and traces transforms using
//! hand-built synthetic protobuf and JSON payloads.

use snapshot_client::SnapshotRegistry;

use super::{transform_metrics, transform_traces};
use crate::arena::{CSV_COLUMN_SEP, CSV_NULL_LITERAL, ScratchArena, SinkFormat, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::tests::{msg, ndjson_sinks, pb, rows};
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};

type TransformFn = fn(
    &MessageView<'_>,
    &TransformContext<'_>,
    &mut ScratchArena,
    &mut [TableRowSink],
    &mut TransformOutputs,
) -> Result<TransformOutcome, crate::transforms::TransformError>;

fn run_with(
    f: TransformFn,
    m: &MessageView<'_>,
    starrocks_enabled: bool,
    sinks: &mut [TableRowSink],
    out: &mut TransformOutputs,
) -> TransformOutcome {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    f(m, &ctx, &mut arena, sinks, out).unwrap()
}

fn derived_batch(point: &[u8]) -> Vec<u8> {
    let mut metric = Vec::new();
    pb::str(6, "ms", &mut metric);
    pb::bytes(20, point, &mut metric);
    let mut batch = Vec::new();
    pb::bytes(20, &metric, &mut batch);
    pb::str(1, "serviceradar.metric.v1", &mut batch);
    batch
}

#[test]
fn derived_metrics_normalize_ids_use_metadata_timestamp_and_fill_not_null_columns() {
    let mut point = Vec::new();
    pb::bytes(
        20,
        &pb::string_entry("service_name", "svc-derived"),
        &mut point,
    );
    pb::bytes(
        21,
        &pb::string_entry("trace_id", "0123456789ABCDEF0123456789ABCDEF"),
        &mut point,
    );
    pb::bytes(
        21,
        &pb::string_entry("timestamp", "2026-01-02T03:04:05Z"),
        &mut point,
    );
    let payload = derived_batch(&point);
    let mut previous = None;
    for (subject, signal) in [
        ("events.otlp.metrics.derived", None),
        ("edge.example.metrics.derived", None),
        ("events.custom.derived", Some("metrics_derived")),
        ("events.custom.metrics.raw", Some("metrics_derived")),
    ] {
        let mut sinks = ndjson_sinks();
        let mut out = TransformOutputs::default();
        let mut message = msg(subject, &payload);
        message.otlp_signal = signal;
        let result = run_with(
            |message, ctx, arena, sinks, out| crate::transforms::dispatch_dataset(
                crate::tables::DatasetId::OtelMetrics, message, ctx, arena, sinks, out,
            ),
            &message, false, &mut sinks, &mut out,
        );
        assert_eq!(result, TransformOutcome::Stored);
        let row = &rows(&sinks, TableId::OtelMetrics)[0];
        let id = check_id(row, 1_767_323_045_000);
        if let Some(first) = previous.replace(id) { assert_eq!(first, id); }
        assert_eq!(row["trace_id"], "0123456789abcdef0123456789abcdef");
    }
    let m = msg("otel.metrics.derived.spans", &payload);

    let mut sinks = ndjson_sinks();
    let mut out = TransformOutputs::default();
    let res = run_with(transform_metrics, &m, false, &mut sinks, &mut out);
    assert_eq!(res, TransformOutcome::Stored);
    let row = &rows(&sinks, TableId::OtelMetrics)[0];
    assert_eq!(row["trace_id"], "0123456789abcdef0123456789abcdef");
    assert_eq!(row["span_id"], "");
    assert_eq!(row["ingest_identity"], "");
    assert_eq!(row["ingest_agent_id"], "");
    assert_eq!(row["ingest_partition"], "");
    assert_eq!(row["timestamp"], "2026-01-02 03:04:05.000000");

    let mut warehouse = ndjson_sinks();
    run_with(transform_metrics, &m, true, &mut warehouse, &mut out);
    assert!(rows(&warehouse, TableId::OtelMetrics)[0]["span_id"].is_null());
}

#[test]
fn derived_metrics_truncated_point_dead_letters() {
    let payload = derived_batch(&[0x0a, 0x02]);
    let m = msg("otel.metrics.derived.spans", &payload);
    let mut sinks = ndjson_sinks();
    let res = run_with(
        transform_metrics,
        &m,
        true,
        &mut sinks,
        &mut TransformOutputs::default(),
    );
    assert!(
        matches!(res, TransformOutcome::DeadLetter { .. }),
        "{res:?}"
    );
}

fn resource_metrics(service: &str, metrics: &[Vec<u8>]) -> Vec<u8> {
    let mut resource = Vec::new();
    pb::bytes(1, &pb::kv_str("service.name", service), &mut resource);
    let mut scope_metrics = Vec::new();
    for m in metrics {
        pb::bytes(2, m, &mut scope_metrics);
    }
    let mut rm = Vec::new();
    pb::bytes(2, &scope_metrics, &mut rm);
    pb::bytes(1, &resource, &mut rm);
    rm
}

#[test]
fn metric_points_catalog_only_resources_with_points_and_saturate_u64() {
    let mut dp = Vec::new();
    pb::fixed64(2, u64::MAX, &mut dp);
    pb::fixed64(3, 1_700_000_000_000_000_000, &mut dp);
    pb::fixed64(4, u64::MAX, &mut dp);
    let mut hist = Vec::new();
    pb::bytes(1, &dp, &mut hist);
    let mut with_point = Vec::new();
    pb::str(1, "latency", &mut with_point);
    pb::bytes(9, &hist, &mut with_point);
    let mut empty_metric = Vec::new();
    pb::str(1, "no_points", &mut empty_metric);

    let mut req = Vec::new();
    pb::bytes(
        1,
        &resource_metrics("svc-empty-rm", &[empty_metric]),
        &mut req,
    );
    pb::bytes(
        1,
        &resource_metrics("svc-with-points", &[with_point]),
        &mut req,
    );
    let mut m = msg("events.custom.metrics.derived", &req);
    m.otlp_signal = Some("metrics_raw");
    let mut sinks = ndjson_sinks();
    let mut out = TransformOutputs::default();
    assert_eq!(
        run_with(transform_metrics, &m, true, &mut sinks, &mut out),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::OtelMetricPoints)[0];
    check_id(row, 1_700_000_000_000);
    assert_eq!(row["count"], i64::MAX);
    assert_eq!(row["start_time_unix_nano"], i64::MAX);
    assert_eq!(row["service_name"], "svc-with-points");
    let catalog: Vec<_> = out
        .state_inputs
        .iter()
        .map(|s| s.idempotency_key.as_str())
        .collect();
    assert_eq!(catalog, [format!("svccat:metrics:svc-with-points:{}", m.received_at_us.div_euclid(60_000_000))]);
}

fn trace_request(span: &[u8]) -> Vec<u8> {
    let mut scope_spans = Vec::new();
    pb::bytes(2, span, &mut scope_spans);
    let mut rs = Vec::new();
    pb::bytes(2, &scope_spans, &mut rs);
    let mut req = Vec::new();
    pb::bytes(1, &rs, &mut req);
    req
}

fn base_span() -> Vec<u8> {
    let mut span = Vec::new();
    pb::bytes(1, &[0x11; 16], &mut span);
    pb::bytes(2, &[0x22; 8], &mut span);
    span
}

#[test]
fn otlp_trace_saturates_u64_nanos_and_dead_letters_bad_attributes() {
    let mut span = base_span();
    pb::fixed64(7, u64::MAX, &mut span);
    pb::fixed64(8, 1_700_000_000_000_000_000, &mut span);
    let req = trace_request(&span);
    let mut sinks = ndjson_sinks();
    let m = msg("otel.traces.raw", &req);
    let res = run_with(
        transform_traces,
        &m,
        true,
        &mut sinks,
        &mut TransformOutputs::default(),
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = &rows(&sinks, TableId::OtelTraces)[0];
    assert!(row.get("created_at").is_none());
    assert_eq!(row["start_time_unix_nano"], i64::MAX);
    assert_eq!(row["timestamp"], "2554-07-21 23:34:33.709551");
    assert_eq!(row["ingest_partition"], "");

    let mut bad = base_span();
    pb::bytes(9, &[0x0a, 0x09, b'x'], &mut bad);
    let req = trace_request(&bad);
    let m = msg("otel.traces.raw", &req);
    let mut sinks = ndjson_sinks();
    let res = run_with(
        transform_traces,
        &m,
        true,
        &mut sinks,
        &mut TransformOutputs::default(),
    );
    assert!(
        matches!(res, TransformOutcome::DeadLetter { .. }),
        "{res:?}"
    );
    assert_eq!(rows(&sinks, TableId::OtelTraces).len(), 0);
}

#[test]
fn json_trace_parses_string_nanos_and_stores_null_not_literal_null() {
    let payload = br#"{"trace_id":"0123456789abcdef0123456789abcdef","span_id":"0123456789abcdef",
        "start_time_unix_nano":"18446744073709551615","end_time_unix_nano":"1700000000000000000",
        "timestamp":"2026-01-02T03:04:05Z","attributes":null,"events":[{"name":"e"}]}"#;
    let m = msg("otel.traces.json", payload);
    let mut sinks = ndjson_sinks();
    let res = run_with(
        transform_traces,
        &m,
        true,
        &mut sinks,
        &mut TransformOutputs::default(),
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = &rows(&sinks, TableId::OtelTraces)[0];
    assert!(row.get("created_at").is_none());
    assert_eq!(row["start_time_unix_nano"], i64::MAX);
    assert_eq!(row["end_time_unix_nano"], 1_700_000_000_000_000_000i64);
    assert_eq!(row["timestamp"], "2026-01-02 03:04:05.000000");
    assert_eq!(row["events"][0]["name"], "e");

    let mut csv: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 4096, 4))
        .collect();
    run_with(
        transform_traces,
        &m,
        true,
        &mut csv,
        &mut TransformOutputs::default(),
    );
    let sink = csv
        .iter()
        .find(|s| s.table() == TableId::OtelTraces)
        .unwrap();
    let fields: Vec<&[u8]> = sink.bytes().split(|&b| b == CSV_COLUMN_SEP).collect();
    assert_eq!(fields[19], CSV_NULL_LITERAL, "attributes");
    assert_eq!(fields[20], CSV_NULL_LITERAL, "resource_attributes");
}

#[test]
fn unsupported_metric_points_are_counted_in_mixed_and_unstored_requests() {
    for (gauge, expected) in [(false, TransformOutcome::AckUnstored), (true, TransformOutcome::Stored)] {
        let mut metrics = Vec::new();
        for (tag, count) in [(10, 2), (11, 3), (5, usize::from(gauge))] {
            let mut data = Vec::new();
            for _ in 0..count {
                let mut point = Vec::new();
                pb::fixed64(3, 1_700_000_000_000_000_000, &mut point);
                if tag == 5 {
                    pb::fixed64(4, 1.0_f64.to_bits(), &mut point);
                }
                pb::bytes(1, &point, &mut data);
            }
            let mut metric = Vec::new();
            pb::str(1, "latency", &mut metric);
            pb::bytes(tag, &data, &mut metric);
            metrics.push(metric);
        }
        let mut req = Vec::new();
        pb::bytes(1, &resource_metrics("example", &metrics), &mut req);
        let mut sinks = ndjson_sinks();
        let mut out = TransformOutputs::default();
        let message = msg("otel.metrics.raw", &req);
        assert_eq!(run_with(transform_metrics, &message, true, &mut sinks, &mut out), expected);
        if gauge {
            check_id(&rows(&sinks, TableId::OtelMetricPoints)[0], 1_700_000_000_000);
        }
        assert_eq!(out.unstored_records, 5);
        assert_eq!(sinks[TableId::OtelMetricPoints.index()].row_count(), usize::from(gauge));
    }
}

fn check_id(row: &serde_json::Value, millis: u64) -> uuid::Uuid {
    let id = uuid::Uuid::parse_str(row["id"].as_str().unwrap()).unwrap();
    assert_eq!(id.get_version_num(), 7);
    assert_eq!(id.get_variant(), uuid::Variant::RFC4122);
    assert_eq!(id.as_u128() >> 80, u128::from(millis));
    id
}

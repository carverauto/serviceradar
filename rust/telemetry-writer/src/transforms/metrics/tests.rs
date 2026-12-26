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

//! Regression tests for `serviceradar.metric.v1` tag merging, tag limits and
//! strict protobuf decoding, using hand-built synthetic batches.

use snapshot_client::SnapshotRegistry;

use super::transform;
use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::tests::{msg, ndjson_sinks, pb, rows};
use crate::transforms::{TransformContext, TransformOutcome, TransformOutputs};

fn batch(metric_tags: &[(&str, &str)], point_attrs: &[(&str, &str)]) -> Vec<u8> {
    let mut point = Vec::new();
    pb::fixed64(1, 1.5f64.to_bits(), &mut point);
    for (k, v) in point_attrs {
        pb::bytes(20, &pb::string_entry(k, v), &mut point);
    }
    let mut metric = Vec::new();
    pb::str(1, "cpu", &mut metric);
    pb::str(2, "gauge", &mut metric);
    for (k, v) in metric_tags {
        pb::bytes(30, &pb::string_entry(k, v), &mut metric);
    }
    pb::bytes(20, &point, &mut metric);
    let mut out = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut out);
    pb::bytes(20, &metric, &mut out);
    out
}

fn run(payload: &[u8], sinks: &mut [TableRowSink]) -> TransformOutcome {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let m = msg("metrics.test", payload);
    transform(
        &m,
        &ctx,
        &mut arena,
        sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap()
}

#[test]
fn point_attributes_override_metric_tags_without_duplicate_keys() {
    let payload = batch(
        &[("host", "metric-host"), ("dc", "a"), ("dc", "b")],
        &[("host", "point-host"), ("core", "3")],
    );
    let mut sinks = ndjson_sinks();
    assert_eq!(run(&payload, &mut sinks), TransformOutcome::Stored);
    let sink = sinks
        .iter()
        .find(|s| s.table() == TableId::TimeseriesMetrics)
        .unwrap();
    let raw = std::str::from_utf8(sink.bytes()).unwrap();
    assert_eq!(raw.matches("\"host\"").count(), 1, "{raw}");
    assert_eq!(raw.matches("\"dc\"").count(), 1, "{raw}");
    let row = &rows(&sinks, TableId::TimeseriesMetrics)[0];
    assert_eq!(row["tags"]["host"], "point-host");
    assert_eq!(row["tags"]["dc"], "b");
    assert_eq!(row["tags"]["core"], "3");
}

#[test]
fn blank_point_override_removes_tag_from_series_key() {
    let mut with_blank = ndjson_sinks();
    run(
        &batch(&[("role", "db")], &[("role", "  ")]),
        &mut with_blank,
    );
    let mut without = ndjson_sinks();
    run(&batch(&[], &[]), &mut without);
    let mut with_value = ndjson_sinks();
    run(&batch(&[("role", "db")], &[]), &mut with_value);
    let key = |s: &[TableRowSink]| rows(s, TableId::TimeseriesMetrics)[0]["series_key"].clone();
    assert_eq!(key(&with_blank[..]), key(&without[..]));
    assert_ne!(key(&with_value[..]), key(&without[..]));
}

#[test]
fn tag_maps_beyond_capacity_dead_letter_instead_of_dropping() {
    let names: Vec<String> = (0..200).map(|i| format!("tag{i:03}")).collect();
    let tags: Vec<(&str, &str)> = names.iter().map(|n| (n.as_str(), "v")).collect();
    let mut sinks = ndjson_sinks();
    let out = run(&batch(&tags[..100], &tags[100..]), &mut sinks);
    assert!(
        matches!(out, TransformOutcome::DeadLetter { ref reason, .. } if reason == "metric_tag_limit_exceeded"),
        "{out:?}"
    );
    assert_eq!(rows(&sinks, TableId::TimeseriesMetrics).len(), 0);

    let mut sinks = ndjson_sinks();
    assert_eq!(
        run(&batch(&tags[..60], &tags[60..120]), &mut sinks),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::TimeseriesMetrics)[0];
    assert_eq!(row["tags"].as_object().unwrap().len(), 120);
}

#[test]
fn truncated_point_dead_letters() {
    let mut metric = Vec::new();
    pb::str(1, "cpu", &mut metric);
    pb::bytes(20, &[0x0a, 0x7f, b'x'], &mut metric);
    let mut payload = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut payload);
    pb::bytes(20, &metric, &mut payload);
    let mut sinks = ndjson_sinks();
    let out = run(&payload, &mut sinks);
    assert!(
        matches!(out, TransformOutcome::DeadLetter { ref reason, .. } if reason == "invalid_metric_batch_protobuf"),
        "{out:?}"
    );
}

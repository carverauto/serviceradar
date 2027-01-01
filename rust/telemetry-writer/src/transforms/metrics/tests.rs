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
    pb::str(6, "bytes", &mut metric);
    for (k, v) in metric_tags {
        pb::bytes(30, &pb::string_entry(k, v), &mut metric);
    }
    pb::bytes(20, &point, &mut metric);
    let mut out = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut out);
    let mut resource = Vec::new();
    pb::str(2, "gateway-a", &mut resource);
    pb::bytes(2, &resource, &mut out);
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

fn inventory_batch(
    device_id: &str,
    target_ip: &str,
    metric_name: &str,
    raw_value: &str,
    if_index: u64,
    metric_meta: &[(&str, &str)],
    point_meta: &[(&str, &str)],
) -> Vec<u8> {
    let mut point = Vec::new();
    if let Ok(number) = raw_value.parse::<f64>() {
        pb::fixed64(1, number.to_bits(), &mut point);
    }
    pb::str(2, raw_value, &mut point);
    pb::uint(4, 1_750_000_000_000_000_000, &mut point);
    if if_index > 0 {
        pb::uint(7, if_index, &mut point);
    }
    for (k, v) in point_meta {
        pb::bytes(
            if *k == "interface" { 20 } else { 21 },
            &pb::string_entry(k, v),
            &mut point,
        );
    }
    let mut metric = Vec::new();
    pb::str(1, metric_name, &mut metric);
    pb::str(
        2,
        if metric_name == "network.bytes_recv" {
            "sysmon.network"
        } else {
            "snmp"
        },
        &mut metric,
    );
    for (k, v) in metric_meta {
        pb::bytes(31, &pb::string_entry(k, v), &mut metric);
    }
    pb::bytes(20, &point, &mut metric);
    let mut res = Vec::new();
    pb::str(1, "agent-1", &mut res);
    pb::str(3, "default", &mut res);
    pb::bytes(
        31,
        &pb::string_entry("target_device_ip", target_ip),
        &mut metric,
    );
    pb::str(9, device_id, &mut res);
    let mut out = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut out);
    pb::bytes(2, &res, &mut out);
    pb::bytes(20, &metric, &mut out);
    out
}

#[test]
fn non_numeric_snmp_emits_core_fact_contract_and_gates_identities() {
    use serviceradar_telemetry_proto::state_input::Payload;

    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = ndjson_sinks();

    apply_test_snapshot(&reg, "device_attribution", br#"{"addresses":[{"partition":"default","ip":"192.0.2.10","confirmed":true,"device_uid":"sr:dev-1"}]}"#);
    let payload = inventory_batch(
        "",
        "192.0.2.10",
        "sysName",
        "edge-rtr-01.example.com",
        2,
        &[
            ("data_type", "octet_string"),
            ("plugin_package_id", "019b1000-0000-7000-8000-000000000001"),
        ],
        &[
            ("non_numeric", "true"),
            ("oid", "1.3.6.1.2.1.1.5.0"),
            ("oid_index", "0"),
            ("snmp_profile_id", "019b1000-0000-7000-8000-000000000002"),
        ],
    );
    let mut out_a = TransformOutputs::default();
    let mut m_a = msg("metrics.snmp", &payload);
    m_a.nats_msg_id = Some("delivery-a");
    assert_eq!(
        transform(&m_a, &ctx, &mut arena, &mut sinks, &mut out_a).unwrap(),
        TransformOutcome::Stored
    );
    assert_eq!(out_a.state_inputs.len(), 1);

    let fact_a = match out_a.state_inputs[0].payload.as_ref().unwrap() {
        Payload::DeviceSnmpFact(f) => f,
        other => panic!("expected DeviceSnmpFact, got {other:?}"),
    };
    assert_eq!(fact_a.device_uid, "sr:dev-1");
    let json: serde_json::Value = serde_json::from_str(&fact_a.facts_json).unwrap();
    assert_eq!(json["oid"], "1.3.6.1.2.1.1.5.0");
    assert_eq!(json["oid_index"], "0");
    assert_eq!(json["oid_name"], "sysName");
    assert_eq!(json["data_type"], "octet_string");
    assert_eq!(json["value"], "edge-rtr-01.example.com");
    assert_eq!(
        json["snmp_profile_id"],
        "019b1000-0000-7000-8000-000000000002"
    );
    assert_eq!(
        json["plugin_package_id"],
        "019b1000-0000-7000-8000-000000000001"
    );

    // Second delivery of same metric gets distinct idempotency key and same block.
    let payload_b = inventory_batch(
        "sr:dev-1",
        "192.0.2.10",
        "sysName",
        "edge-rtr-02.example.com",
        2,
        &[("data_type", "octet_string")],
        &[("non_numeric", "true"), ("oid", "1.3.6.1.2.1.1.5.0")],
    );
    let mut out_b = TransformOutputs::default();
    let mut m_b = msg("metrics.snmp", &payload_b);
    m_b.nats_msg_id = Some("delivery-b");
    assert_eq!(
        transform(&m_b, &ctx, &mut arena, &mut sinks, &mut out_b).unwrap(),
        TransformOutcome::Stored
    );
    assert_eq!(out_a.state_inputs[0].block, out_b.state_inputs[0].block);
    assert_ne!(
        out_a.state_inputs[0].idempotency_key,
        out_b.state_inputs[0].idempotency_key
    );
    let no_oid_no_ip = inventory_batch(
        "sr:dev-1",
        "",
        "sysName",
        "val",
        2,
        &[],
        &[("non_numeric", "true")],
    );
    let mut out_empty = TransformOutputs::default();
    assert_eq!(
        transform(&m_a, &ctx, &mut arena, &mut sinks, &mut out_empty).unwrap(),
        TransformOutcome::Stored
    );
    let mut out_gated = TransformOutputs::default();
    let m_gated = msg("metrics.snmp", &no_oid_no_ip);
    assert_eq!(
        transform(&m_gated, &ctx, &mut arena, &mut sinks, &mut out_gated).unwrap(),
        TransformOutcome::AckUnstored
    );
    assert!(out_gated.state_inputs.is_empty());
}

pub(crate) fn apply_test_snapshot(reg: &SnapshotRegistry, name: &str, bytes: &[u8]) {
    let manifest = snapshot_client::SnapshotManifest {
        name: name.to_owned(),
        version: 1,
        sha256: snapshot_client::sha256_hex(bytes),
        published_at_ns: 1_750_000_000_000_000_000,
        storage: snapshot_client::SnapshotStorage::Kv {
            bucket: "TEST".to_owned(),
            key: name.to_owned(),
        },
    };
    reg.apply_snapshot_bytes(&manifest, bytes).unwrap();
}

#[test]
fn metric_candidates_honor_inline_max_bytes_and_defer_oversized() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(&reg, "settings", br#"{"candidate_inline_max_bytes":550}"#);
    let rule_json = serde_json::json!({
        "metric_rules": [{
            "rule_id": "m-rule-1",
            "rule_revision": 1,
            "name": "m-rule-1",
            "enabled": true,
            "priority": 50,
            "signal": "metric",
            "match": {
                "metric_name": "cpu",
                "unit": "bytes",
                "gateway_id": "gateway-a", "tag_equals": {"host":"node-01.example.com","extra":"x".repeat(600)},
                "condition": { "comparison": "gte", "threshold": 1.0 }
            },
            "group_by": ["unit", "gateway_id"]
        }]
    });
    let rule_bytes = serde_json::to_vec(&rule_json).unwrap();
    apply_test_snapshot(&reg, "rule_set", &rule_bytes);

    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut out = TransformOutputs::default();
    let mut sinks = ndjson_sinks();
    let payload = batch(
        &[("host", "node-01.example.com")],
        &[("extra", &"x".repeat(600))],
    );
    let result = transform(
        &msg("metrics.test", &payload),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(result, TransformOutcome::Stored);
    assert!(out.candidates.is_empty());
    assert_eq!(out.deferred_candidates.len(), 1);
    let group: serde_json::Value =
        serde_json::from_str(&out.deferred_candidates[0].group_values_json).unwrap();
    assert_eq!(
        group,
        serde_json::json!({"unit":"bytes","gateway_id":"gateway-a"})
    );
    let c = &out.deferred_candidates[0];
    assert!(
        c.truncated_to_reference
            && c.inline_payload_json.is_empty()
            && prost::Message::encoded_len(c) <= 550
    );
    let fields: serde_json::Value = serde_json::from_str(&c.rule_read_fields_json).unwrap();
    assert_eq!(fields["metric_name"], "cpu");
    assert_eq!(fields["value"], 1.5);
    assert_eq!(fields["tags.host"], "node-01.example.com");
}

#[test]
fn invalid_schema_never_writes_a_point() {
    let payload = batch(&[], &[]);
    let mut sinks = ndjson_sinks();
    let mut unsupported = payload.clone();
    unsupported[2] = b'x';
    for bytes in [
        &unsupported[..],
        &payload[2 + "serviceradar.metric.v1".len()..],
    ] {
        assert!(matches!(
            run(bytes, &mut sinks),
            TransformOutcome::DeadLetter { .. }
        ));
        assert!(sinks.iter().all(|s| s.row_count() == 0));
    }
}

#[test]
fn numeric_points_resolve_agent_and_polled_devices_separately() {
    use serviceradar_telemetry_proto::state_input::Payload;
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(&reg, "device_attribution", br#"{"addresses":[{"partition":"default","ip":"192.0.2.10","confirmed":true,"device_uid":"sr:polled"}],"agents":[{"agent_id":"agent-1","device_uid":"sr:agent"}],"interfaces":[{"device_uid":"sr:agent","if_name":"eth0","if_index":7,"recent":true}]}"#);
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut out = TransformOutputs::default();
    let mut sinks = ndjson_sinks();
    let network = inventory_batch(
        "",
        "",
        "network.bytes_recv",
        "42",
        7,
        &[],
        &[
            ("interface", "eth0"),
            ("interface_kind", "ethernet"),
            ("oper_state", "up"),
        ],
    );
    let mut host = inventory_batch(
        "obsolete",
        "",
        "network.bytes_recv",
        "42",
        0,
        &[],
        &[
            ("interface", "eth0"),
            ("interface_kind", "ethernet"),
            ("oper_state", "up"),
        ],
    );
    let mut identity = Vec::new();
    pb::str(1, "sysmon-metrics", &mut identity);
    pb::bytes(3, &identity, &mut host);
    for payload in [
        inventory_batch(
            "",
            "192.0.2.10",
            "counter",
            "42",
            7,
            &[("oid", "old")],
            &[("oid", "1.3.6")],
        ),
        host,
        network,
    ] {
        let mut before = ndjson_sinks();
        assert_eq!(run(&payload, &mut before), TransformOutcome::Stored);
        assert_eq!(
            transform(
                &msg("metrics.example", &payload),
                &ctx,
                &mut ScratchArena::with_defaults(),
                &mut sinks,
                &mut out
            )
            .unwrap(),
            TransformOutcome::Stored
        );
        let after = rows(&sinks, TableId::TimeseriesMetrics);
        assert_eq!(
            rows(&before, TableId::TimeseriesMetrics)[0]["series_key"],
            after.last().unwrap()["series_key"]
        );
    }
    let Some(Payload::DeviceSnmpFact(f)) = &out.state_inputs[0].payload else {
        panic!()
    };
    assert_eq!(f.device_uid, "sr:polled");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&f.facts_json).unwrap()["oid"],
        "1.3.6"
    );
    let Some(Payload::InterfaceHostObservation(i)) = &out.state_inputs[1].payload else {
        panic!()
    };
    assert_eq!(i.device_uid, "sr:agent");
    assert_eq!(i.if_index, 7);
    let metrics = rows(&sinks, TableId::TimeseriesMetrics);
    assert_eq!(metrics[0]["metadata"]["oid"], "1.3.6");
    assert_eq!(metrics[1]["metadata"]["interface_kind"], "ethernet");
    assert_eq!(metrics[1]["tags"]["interface"], "eth0");
    assert_eq!(out.state_inputs.len(), 2);
    assert!(metrics[2]["device_id"].is_null());
}

#[test]
fn plugin_identifiers_require_approved_source_and_attestation() {
    use serviceradar_telemetry_proto::state_input::Payload;
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "device_attribution",
        br#"{
        "plugin_assignments":[{"assignment_id":"p","agent_id":"agent-1","partition":"default",
                               "sources":["example"],"plugin_name":"test"}],
        "identifiers":{"default":{"example:1":"sr:ok","other:1":"sr:wrong"}}
    }"#,
    );
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut keys = Vec::new();
    for (reference, attestor, expected) in [
        ("example:1", "gateway", "sr:ok"),
        ("other:1", "gateway", "other:1"),
        ("example:1", "", "example:1"),
    ] {
        let mut out = TransformOutputs::default();
        let mut sinks = ndjson_sinks();
        let mut payload =
            inventory_batch(reference, "", "counter", "42", 7, &[("oid", "1.3.6")], &[]);
        let mut identity = Vec::new();
        pb::str(1, "wasm-plugin", &mut identity);
        pb::str(3, "p", &mut identity);
        pb::str(5, attestor, &mut identity);
        pb::bytes(3, &identity, &mut payload);
        transform(
            &msg("metrics.example", &payload),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        let metrics = rows(&sinks, TableId::TimeseriesMetrics);
        assert_eq!(metrics[0]["device_id"], expected);
        keys.push(metrics[0]["series_key"].as_str().unwrap().to_owned());
        let Some(Payload::DeviceSnmpFact(f)) = &out.state_inputs[0].payload else {
            panic!()
        };
        assert_eq!(f.device_uid, expected);
    }
    assert_eq!(keys[0], keys[2]);
    assert_ne!(keys[0], keys[1]);
}

#[test]
fn web_property_points_exclude_ip_attribution() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "device_attribution",
        br#"{"addresses":[
        {"partition":"default","ip":"192.0.2.10","confirmed":true,"device_uid":"sr:polled"}
    ]}"#,
    );
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    for (property, expected) in [("journey", None), (" ", Some("sr:polled"))] {
        let payload = batch(&[("host", "192.0.2.10")], &[("web_property_id", property)]);
        let mut sinks = ndjson_sinks();
        let mut message = msg("metrics.test", &payload);
        message.ingest_partition = "default";
        transform(
            &message,
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap();
        assert_eq!(
            rows(&sinks, TableId::TimeseriesMetrics)[0]["device_id"].as_str(),
            expected
        );
    }
}

#[test]
fn metric_candidates_distinguish_gateways_for_the_same_point() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "rule_set",
        br#"{"metric_rules":[
        {"rule_id":"cpu","signal":"metric","match":{"metric_name":"cpu"},"group_by":[]}
    ]}"#,
    );
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    apply_test_snapshot(&reg, "settings", br#"{"candidate_inline_max_bytes":300}"#);
    for tags in [&[][..], &[("metric_name", "cpu")][..]] {
        let mut sinks = ndjson_sinks();
        let mut out = TransformOutputs::default();
        for gateway in ["gateway-a", "gateway-b"] {
            let mut payload = batch(tags, &[]);
            let mut resource = Vec::new();
            pb::str(2, gateway, &mut resource);
            pb::bytes(2, &resource, &mut payload);
            transform(
                &msg("metrics.test", &payload),
                &ctx,
                &mut ScratchArena::with_defaults(),
                &mut sinks,
                &mut out,
            )
            .unwrap();
        }
        let stored = rows(&sinks, TableId::TimeseriesMetrics);
        assert_eq!(stored[0]["series_key"], stored[1]["series_key"]);
        assert_eq!(stored[0]["timestamp"], stored[1]["timestamp"]);
        assert_ne!(stored[0]["gateway_id"], stored[1]["gateway_id"]);
        let [a, b] = out.deferred_candidates.as_slice() else {
            panic!("expected two candidates")
        };
        assert_ne!(a.record_id, b.record_id);
        for (candidate, row) in [a, b].into_iter().zip(&stored) {
            let key: serde_json::Value =
                serde_json::from_str(&candidate.stored_record_ref).unwrap();
            assert_eq!(key["timestamp_us"], 1_750_000_000_000_000_i64);
            for name in [
                "gateway_id",
                "series_key",
                "partition",
                "metric_name",
                "device_id",
            ] {
                assert_eq!(key.get(name), Some(&row[name]));
            }
        }
        assert_ne!(a.candidate_id, b.candidate_id);
    }
}

#[test]
fn series_identity_tracks_changed_point_tags_across_batches() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = ndjson_sinks();
    for tag in ["one", "two", "one"] {
        let data = batch(&[], &[("host", tag)]);
        transform(
            &msg("metrics.test", &data),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap();
    }
    let values = rows(&sinks, TableId::TimeseriesMetrics);
    assert_ne!(values[0]["series_key"], values[1]["series_key"]);
    assert_eq!(values[0]["series_key"], values[2]["series_key"]);
}

#[test]
fn trapd_metric_batch_decodes_all_16_points_with_distinct_instance_series_keys() {
    let build_batch = |instance: &str| {
        let emitted_ns = 1_750_000_000_123_000_000u64;
        let mut resource = Vec::new();
        pb::str(4, "serviceradar-trapd", &mut resource);
        pb::bytes(20, &pb::string_entry("instance", instance), &mut resource);
        pb::bytes(
            20,
            &pb::string_entry("catalog_shipped_digest", "sha256:shipped"),
            &mut resource,
        );

        let mut identity = Vec::new();
        pb::str(1, "trapd-metrics", &mut identity);
        pb::str(2, "serviceradar.metric.v1", &mut identity);
        pb::str(3, instance, &mut identity);
        pb::str(4, "trapd", &mut identity);

        let mut out = Vec::new();
        pb::str(1, "serviceradar.metric.v1", &mut out);
        pb::bytes(2, &resource, &mut out);
        pb::bytes(3, &identity, &mut out);
        pb::uint(6, emitted_ns, &mut out);

        let specs = [
            ("trapd.received", true, "1", 10u64),
            ("trapd.malformed", true, "1", 1),
            ("trapd.published", true, "1", 9),
            ("trapd.failed", true, "1", 0),
            ("trapd.spooled", true, "1", 0),
            ("trapd.replayed", true, "1", 0),
            ("trapd.truncated_datagrams", true, "1", 0),
            ("trapd.inform_answered", true, "1", 2),
            ("trapd.inform_deduped", true, "1", 0),
            ("trapd.inform_dropped_unanswered", true, "1", 0),
            ("trapd.kernel_drops", true, "1", 0),
            ("trapd.granted_buf_bytes", false, "bytes", 4_194_304),
            ("trapd.spool_bytes", false, "bytes", 0),
            ("trapd.spool_batches", false, "1", 0),
            ("trapd.catalog_swaps", true, "1", 1),
            ("trapd.catalog_errors", true, "1", 0),
        ];

        for (name, is_counter, unit, val) in specs {
            let mut point = Vec::new();
            if val != 0 {
                pb::fixed64(1, (val as f64).to_bits(), &mut point);
            }
            pb::str(2, &val.to_string(), &mut point);
            pb::uint(3, 3, &mut point);
            pb::uint(4, emitted_ns, &mut point);

            let mut metric = Vec::new();
            pb::str(1, name, &mut metric);
            if is_counter {
                pb::str(2, "sum", &mut metric);
                pb::uint(3, 2, &mut metric);
                pb::uint(4, 2, &mut metric);
                pb::uint(5, 1, &mut metric);
            } else {
                pb::str(2, "gauge", &mut metric);
                pb::uint(3, 1, &mut metric);
            }
            pb::str(6, unit, &mut metric);
            pb::bytes(20, &point, &mut metric);
            pb::bytes(30, &pb::string_entry("instance", instance), &mut metric);
            pb::bytes(20, &metric, &mut out);
        }
        out
    };

    let mut sinks_a = ndjson_sinks();
    assert_eq!(
        run(&build_batch("trapd-a"), &mut sinks_a),
        TransformOutcome::Stored
    );
    let rows_a = rows(&sinks_a, TableId::TimeseriesMetrics);
    assert_eq!(rows_a.len(), 16);
    assert_eq!(rows_a[0]["metric_name"], "trapd.received");
    assert_eq!(rows_a[0]["metric_type"], "sum");
    assert_eq!(rows_a[0]["is_delta"], false);
    assert_eq!(rows_a[0]["tags"]["source"], "trapd-metrics");
    assert_eq!(rows_a[0]["tags"]["instance"], "trapd-a");
    assert_eq!(rows_a[11]["metric_name"], "trapd.granted_buf_bytes");
    assert_eq!(rows_a[11]["metric_type"], "gauge");
    assert_eq!(rows_a[11]["unit"], "bytes");

    let mut sinks_b = ndjson_sinks();
    assert_eq!(
        run(&build_batch("trapd-b"), &mut sinks_b),
        TransformOutcome::Stored
    );
    let rows_b = rows(&sinks_b, TableId::TimeseriesMetrics);
    assert_ne!(rows_a[0]["series_key"], rows_b[0]["series_key"]);
}

#[test]
fn snmp_fact_and_ifhost_dedup_across_windows_and_value_changes() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "device_attribution",
        br#"{"addresses":[{"partition":"default","ip":"192.0.2.42","confirmed":true,"device_uid":"sr:dedup-snmp-1"}],"agents":[{"agent_id":"agent-dedup-1","device_uid":"sr:dedup-ifhost-1"}],"interfaces":[{"device_uid":"sr:dedup-ifhost-1","if_name":"eth0","if_index":9,"recent":true}]}"#,
    );
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = ndjson_sinks();

    let snmp_payload = |value: &str, profile: &str| {
        inventory_batch(
            "",
            "192.0.2.42",
            "sysDescr",
            value,
            2,
            &[("data_type", "octet_string")],
            &[
                ("non_numeric", "true"),
                ("oid", "1.3.6.1.2.1.1.1.0"),
                ("oid_index", "0"),
                ("snmp_profile_id", profile),
            ],
        )
    };

    let base_us = 1_750_000_200_000_000i64;
    let mut run_at = |payload: &[u8], received_at_us: i64, id: &str| {
        let mut out = TransformOutputs::default();
        let mut m = msg("metrics.snmp", payload);
        m.received_at_us = received_at_us;
        m.nats_msg_id = Some(id);
        let outcome = transform(&m, &ctx, &mut arena, &mut sinks, &mut out).unwrap();
        (outcome, out)
    };

    let p1 = snmp_payload("ExampleOS 1.0", "019b1000-0000-7000-8000-000000000010");
    // First emission stages a key; before commit_seen_keys, a retry must NOT be suppressed.
    let (_, out1) = run_at(&p1, base_us, "snmp-1");
    assert_eq!(out1.state_inputs.len(), 1);
    assert_eq!(out1.pending_seen_keys.len(), 1);
    let (_, out_retry) = run_at(&p1, base_us + 10_000_000, "snmp-retry");
    assert_eq!(out_retry.state_inputs.len(), 1);
    crate::transforms::commit_seen_keys(&out1.pending_seen_keys);

    // Same value & profile in the same 15-minute window is suppressed.
    let (_, out_dup) = run_at(&p1, base_us + 60_000_000, "snmp-dup");
    assert!(out_dup.state_inputs.is_empty());
    assert!(out_dup.pending_seen_keys.is_empty());

    // Changed value in the same window emits immediately.
    let p_val = snmp_payload("ExampleOS 1.1", "019b1000-0000-7000-8000-000000000010");
    let (_, out_val) = run_at(&p_val, base_us + 60_000_000, "snmp-val");
    assert_eq!(out_val.state_inputs.len(), 1);
    crate::transforms::commit_seen_keys(&out_val.pending_seen_keys);

    // Changed profile in the same window emits immediately.
    let p_prof = snmp_payload("ExampleOS 1.1", "019b1000-0000-7000-8000-000000000011");
    let (_, out_prof) = run_at(&p_prof, base_us + 60_000_000, "snmp-prof");
    assert_eq!(out_prof.state_inputs.len(), 1);

    // Next 15-minute window refreshes unchanged fact.
    let (_, out_next) = run_at(&p1, base_us + 900_000_000, "snmp-next-window");
    assert_eq!(out_next.state_inputs.len(), 1);

    // Values exceeding 256 bytes use the digest fallback without truncation collisions.
    let long_a = format!("{}a", "x".repeat(280));
    let long_b = format!("{}b", "x".repeat(280));
    let p_long_a = snmp_payload(&long_a, "019b1000-0000-7000-8000-000000000010");
    let p_long_b = snmp_payload(&long_b, "019b1000-0000-7000-8000-000000000010");
    let (_, out_long_a) = run_at(&p_long_a, base_us, "snmp-long-a");
    assert_eq!(out_long_a.state_inputs.len(), 1);
    crate::transforms::commit_seen_keys(&out_long_a.pending_seen_keys);
    let (_, out_long_a_dup) = run_at(&p_long_a, base_us + 1_000_000, "snmp-long-a-dup");
    assert!(out_long_a_dup.state_inputs.is_empty());
    let (_, out_long_b) = run_at(&p_long_b, base_us + 1_000_000, "snmp-long-b");
    assert_eq!(out_long_b.state_inputs.len(), 1);

    // InterfaceHostObservation dedups unchanged rows within 5 minutes and emits on state change or next window.
    let ifhost_payload = |oper_state: &str| {
        let mut p = inventory_batch(
            "obsolete",
            "",
            "network.bytes_recv",
            "42",
            9,
            &[],
            &[
                ("interface", "eth0"),
                ("interface_kind", "ethernet"),
                ("oper_state", oper_state),
                ("interface_mac", "02:00:5e:10:00:01"),
            ],
        );
        let mut resource = Vec::new();
        pb::str(1, "agent-dedup-1", &mut resource);
        pb::str(3, "default", &mut resource);
        pb::bytes(2, &resource, &mut p);
        let mut identity = Vec::new();
        pb::str(1, "sysmon-metrics", &mut identity);
        pb::bytes(3, &identity, &mut p);
        p
    };

    let if_up = ifhost_payload("up");
    let (_, out_if1) = run_at(&if_up, base_us, "if-1");
    assert_eq!(out_if1.state_inputs.len(), 1);
    crate::transforms::commit_seen_keys(&out_if1.pending_seen_keys);
    let (_, out_if_dup) = run_at(&if_up, base_us + 60_000_000, "if-dup");
    assert!(out_if_dup.state_inputs.is_empty());
    let if_down = ifhost_payload("down");
    let (_, out_if_down) = run_at(&if_down, base_us + 60_000_000, "if-down");
    assert_eq!(out_if_down.state_inputs.len(), 1);
    let (_, out_if_next) = run_at(&if_up, base_us + 300_000_000, "if-next-window");
    assert_eq!(out_if_next.state_inputs.len(), 1);
}

#[test]
fn gnmi_lanes_recovery_and_hardware_envelope_metadata_are_not_suppressed() {
    use serviceradar_telemetry_proto::state_input::Payload;

    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: false,
        msg_idx: 0,
    };
    let block = serviceradar_telemetry_proto::partition::block_for_key("sr:device-1");
    let subject = format!("metrics.v1.b{block:03}.gnmi.ZGVmYXVsdA.Y29sbGVjdG9yLTE.c3I6ZGV2aWNlLTE");
    let build_gnmi_rx_batch = |points: &[(&str, f64)]| {
        let mut resource = Vec::new();
        pb::str(3, "default", &mut resource);
        pb::str(9, "sr:device-1", &mut resource);
        let mut identity = Vec::new();
        pb::str(1, "gnmi", &mut identity);
        pb::str(2, "serviceradar.metric.v1", &mut identity);
        pb::str(3, "collector-1", &mut identity);
        pb::str(4, "collector", &mut identity);

        let mut metric = Vec::new();
        pb::str(1, "gnmi.transceiver.rx_power", &mut metric);
        pb::str(2, "gnmi", &mut metric);
        pb::uint(3, 1, &mut metric); // GAUGE
        pb::str(6, "dBm", &mut metric);
        for &(channel, val) in points {
            let mut pt = Vec::new();
            pb::fixed64(1, val.to_bits(), &mut pt);
            pb::str(2, &format!("{val}"), &mut pt);
            pb::uint(3, 1, &mut pt); // DOUBLE
            pb::uint(4, 1_800_000_000_000_000_000, &mut pt);
            let mut comp = Vec::new();
            pb::str(1, "component", &mut comp);
            pb::str(2, "Ethernet1/1", &mut comp);
            pb::bytes(20, &comp, &mut pt);
            let mut ch = Vec::new();
            pb::str(1, "channel", &mut ch);
            pb::str(2, channel, &mut ch);
            pb::bytes(20, &ch, &mut pt);
            pb::bytes(20, &pt, &mut metric);
        }

        let mut batch = Vec::new();
        pb::str(1, "serviceradar.metric.v1", &mut batch);
        pb::bytes(2, &resource, &mut batch);
        pb::bytes(3, &identity, &mut batch);
        pb::str(4, "gnmi-msg-1", &mut batch);
        pb::bytes(20, &metric, &mut batch);
        batch
    };

    let run_gnmi = |payload: &[u8], ts_us: i64, seq: u64| {
        let mut sinks = ndjson_sinks();
        let mut out = TransformOutputs::default();
        let mut m = msg(&subject, payload);
        m.received_at_us = ts_us;
        m.stream_seq = seq;
        let outcome = transform(&m, &ctx, &mut ScratchArena::with_defaults(), &mut sinks, &mut out)
            .unwrap();
        assert_eq!(outcome, TransformOutcome::Stored);
        crate::transforms::commit_seen_keys(&out.pending_seen_keys);
        out
    };

    // Two distinct channels with identical RX power must BOTH emit DeviceSnmpFact.
    let p_two_lanes = build_gnmi_rx_batch(&[("1", -6.0), ("2", -6.0)]);
    let out1 = run_gnmi(&p_two_lanes, 1_800_000_000_000_000, 1);
    assert_eq!(out1.state_inputs.len(), 2);
    let channels: Vec<String> = out1
        .state_inputs
        .iter()
        .map(|si| {
            let Some(Payload::DeviceSnmpFact(f)) = &si.payload else {
                panic!("expected DeviceSnmpFact");
            };
            serde_json::from_str::<serde_json::Value>(&f.facts_json).unwrap()["channel"]
                .as_str()
                .unwrap()
                .to_owned()
        })
        .collect();
    assert_eq!(channels, vec!["1", "2"]);

    // Alarm then recovery to previously seen -6.0 within 15 minutes must NOT be suppressed.
    let p_alarm = build_gnmi_rx_batch(&[("1", -25.0)]);
    let out_alarm = run_gnmi(&p_alarm, 1_800_000_060_000_000, 2);
    assert_eq!(out_alarm.state_inputs.len(), 1);
    let p_recover = build_gnmi_rx_batch(&[("1", -6.0)]);
    let out_recover = run_gnmi(&p_recover, 1_800_000_120_000_000, 3);
    assert_eq!(out_recover.state_inputs.len(), 1);

    // Hardware sensor envelope with identical value but changed status must NOT be suppressed.
    let build_sensor_env = |status: &str| {
        inventory_batch(
            "sr:device-1",
            "",
            "hardware.sensor.temperature",
            "68",
            0,
            &[
                ("oid", "metrics.hardware.sensors:hardware.sensor.temperature"),
                ("oid_index", "202"),
                ("sensor_index", "202"),
                ("status", status),
                ("high_warn", "65"),
            ],
            &[],
        )
    };
    let mut sinks = ndjson_sinks();
    let mut out_s1 = TransformOutputs::default();
    let env_ok = build_sensor_env("ok");
    let m1 = msg("metrics.hardware.sensors", &env_ok);
    assert_eq!(
        transform(&m1, &ctx, &mut ScratchArena::with_defaults(), &mut sinks, &mut out_s1).unwrap(),
        TransformOutcome::Stored
    );
    crate::transforms::commit_seen_keys(&out_s1.pending_seen_keys);
    assert_eq!(out_s1.state_inputs.len(), 1);

    let mut out_s2 = TransformOutputs::default();
    let env_warn = build_sensor_env("warning");
    let mut m2 = msg("metrics.hardware.sensors", &env_warn);
    m2.stream_seq = 2;
    assert_eq!(
        transform(&m2, &ctx, &mut ScratchArena::with_defaults(), &mut sinks, &mut out_s2).unwrap(),
        TransformOutcome::Stored
    );
    assert_eq!(out_s2.state_inputs.len(), 1);
}

mod defaults;
mod gnmi;
mod gnmi_rejections;

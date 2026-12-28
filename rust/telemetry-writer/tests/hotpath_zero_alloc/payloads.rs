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

//! Synthetic protobuf payload and snapshot builders for zero-allocation hot-path tests.

use std::collections::BTreeMap;

use serviceradar_telemetry_writer::arena::{SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::TableId;
use snapshot_client::{
    AgentAttributionEntry, ConfirmedAddressEntry, DeviceAttributionSnapshot, FlowAppRulesSnapshot,
    GeoEntry, GeoPrefixEntry, NetworkTriesSnapshot, OuiTableSnapshot, PrefixTagEntry,
    ProviderPrefixEntry, RawDeviceAttributionSnapshot, RawFlowAppRule, RawFlowAppRulesSnapshot,
    RawNetworkTriesSnapshot, RawOuiTableSnapshot, SnapshotManifest, SnapshotName, SnapshotRegistry,
    SnapshotStorage, sha256_hex,
};

pub const SYNTHETIC_TS_MICROS: i64 = 1_768_478_400_123_456; // 2026-01-15 12:00:00.123456 UTC
const SYNTHETIC_TS_NANOS: u64 = 1_768_478_400_123_456_000;
pub const SYNTHETIC_TRACE_ID: [u8; 16] = [
    0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xa0, 0xb0, 0xc0, 0xd0, 0xe0, 0xf0, 0x01,
];
pub const SYNTHETIC_SPAN_ID: [u8; 8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88];
pub const SYNTHETIC_UUID: [u8; 16] = [
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
];

// ---------------------------------------------------------------------------
// Minimal dependency-free protobuf wire encoder for synthetic fixtures
// ---------------------------------------------------------------------------

#[path = "../../fixtures/wire.rs"]
mod wire;
use wire::*;

pub fn build_otlp_logs_payload(service: &str, body: &str, source_ip: &str) -> Vec<u8> {
    let mut log_rec = Vec::new();
    encode_fixed64_field(1, SYNTHETIC_TS_NANOS, &mut log_rec); // time_unix_nano
    encode_varint_field(2, 9, &mut log_rec); // severity_number = INFO
    encode_str_field(3, "INFO", &mut log_rec); // severity_text
    let mut body_val = Vec::new();
    encode_str_field(1, body, &mut body_val);
    encode_bytes_field(5, &body_val, &mut log_rec); // body
    encode_bytes_field(6, &encode_kv_string("label", "service_name"), &mut log_rec);
    encode_bytes_field(6, &encode_kv_string("region", "example"), &mut log_rec);
    if service == "SÝSLOG.example.com" {
        for (key, value) in [
            ("serviceradar.ingest.subject", "forged"),
            ("event_type", "waf.finding"),
            ("waf.client_ip", "192.0.2.2"),
            ("waf.request_id", "req-example"),
            ("waf.rule_id", "example"),
            ("waf.request_path", "/example"),
        ] {
            encode_bytes_field(6, &encode_kv_string(key, value), &mut log_rec);
        }
        let mut fields = Vec::new();
        encode_bytes_field(1, &encode_kv_string("origin", "example"), &mut fields);
        let mut any = Vec::new();
        encode_bytes_field(6, &fields, &mut any);
        let mut ingest = Vec::new();
        encode_str_field(1, "serviceradar.ingest", &mut ingest);
        encode_bytes_field(2, &any, &mut ingest);
        encode_bytes_field(6, &ingest, &mut log_rec);
    } else {
        encode_bytes_field(
            6,
            &encode_kv_string("event_type", &"A".repeat(300)),
            &mut log_rec,
        );
    }
    encode_bytes_field(6, &encode_kv_string("source_ip", source_ip), &mut log_rec);
    encode_bytes_field(
        6,
        &encode_kv_string("serviceradar.column.source_ip", source_ip),
        &mut log_rec,
    );
    encode_bytes_field(
        6,
        &encode_kv_string("serviceradar.column.service_name", service),
        &mut log_rec,
    );
    encode_bytes_field(
        6,
        &encode_kv_string("host.name", "host01.example.com"),
        &mut log_rec,
    );
    encode_bytes_field(9, &SYNTHETIC_TRACE_ID, &mut log_rec); // trace_id
    encode_bytes_field(10, &SYNTHETIC_SPAN_ID, &mut log_rec); // span_id
    encode_fixed64_field(11, SYNTHETIC_TS_NANOS, &mut log_rec); // observed_time_unix_nano

    let mut scope_logs = Vec::new();
    encode_bytes_field(2, &log_rec, &mut scope_logs);
    encode_str_field(3, "otlp-normalized-v1", &mut scope_logs);

    let mut resource = Vec::new();
    encode_bytes_field(1, &encode_kv_string("service.name", service), &mut resource);

    let mut resource_logs = Vec::new();
    encode_bytes_field(1, &resource, &mut resource_logs);
    encode_bytes_field(2, &scope_logs, &mut resource_logs);
    encode_str_field(3, "otlp-normalized-v1", &mut resource_logs);

    let mut req = Vec::new();
    encode_bytes_field(1, &resource_logs, &mut req);
    req
}

/// Synthetic `serviceradar.metric.v1.MetricBatch` containing `point_count` numeric samples.
pub fn build_metric_batch_payload(point_count: usize, offset_ns: u64) -> Vec<u8> {
    let mut resource = Vec::new();
    encode_str_field(1, "agent-example-01", &mut resource); // agent_id
    encode_str_field(2, "gateway-example-01", &mut resource); // gateway_id
    encode_str_field(3, "default", &mut resource); // partition
    encode_str_field(4, "sysmon", &mut resource); // service_name
    encode_str_field(7, "192.0.2.10", &mut resource); // host_ip
    encode_str_field(8, "192.0.2.10", &mut resource); // target_device_ip
    encode_str_field(9, "00000000-0000-4000-8000-000000000001", &mut resource); // device_id

    let mut metric = Vec::new();
    encode_str_field(1, "system.cpu.utilization", &mut metric); // name
    encode_str_field(2, "gauge", &mut metric); // metric_type
    encode_varint_field(3, 1, &mut metric); // kind = METRIC_KIND_GAUGE
    if (offset_ns / 100_000_000).is_multiple_of(2) {
        encode_str_field(6, "1", &mut metric);
    }
    encode_bytes_field(
        30,
        &encode_string_map_entry("host", "host01.example.com"),
        &mut metric,
    ); // tags
    encode_bytes_field(
        30,
        &encode_string_map_entry("label", "metric_name \"example\"\n"),
        &mut metric,
    );
    encode_bytes_field(
        31,
        &encode_string_map_entry("region", "example"),
        &mut metric,
    );
    for i in 0..point_count {
        let mut pt = Vec::new();
        encode_f64_field(1, 0.125 + (i as f64) * 0.001, &mut pt); // value
        encode_varint_field(
            4,
            SYNTHETIC_TS_NANOS + offset_ns + (i as u64) * 1_000_000,
            &mut pt,
        ); // observed_at_unix_nano
        encode_bytes_field(
            20,
            &encode_string_map_entry("core", &i.to_string()),
            &mut pt,
        ); // attributes
        encode_bytes_field(20, &pt, &mut metric); // Metric.points
    }

    let mut batch = Vec::new();
    encode_str_field(1, "serviceradar.metric.v1", &mut batch); // schema_version
    encode_bytes_field(2, &resource, &mut batch);
    let mut identity = Vec::new();
    encode_str_field(1, "sysmon-metrics", &mut identity);
    encode_bytes_field(3, &identity, &mut batch);
    encode_varint_field(6, SYNTHETIC_TS_NANOS, &mut batch); // emitted_at_unix_nano
    encode_bytes_field(20, &metric, &mut batch); // metrics
    let step = offset_ns / 100_000_000;
    for (name, kind) in [
        ("ifInOctets", "snmp"),
        ("network.bytes_recv", "sysmon.network"),
    ] {
        let mut sample = Vec::new();
        encode_str_field(1, name, &mut sample);
        encode_str_field(2, kind, &mut sample);
        let mut point = Vec::new();
        encode_f64_field(1, 42.0 + step as f64, &mut point);
        encode_varint_field(7, 7 + step, &mut point);
        if kind == "snmp" {
            encode_bytes_field(
                31,
                &encode_string_map_entry("oid", "1.3.6.1.2.1.2.2.1.10.7"),
                &mut sample,
            );
        } else {
            encode_bytes_field(
                20,
                &encode_string_map_entry("interface", "eth0"),
                &mut point,
            );
            for (key, value) in [
                ("interface_kind", "ethernet"),
                ("oper_state", "up"),
                ("interface_mac", "00:00:5e:00:53:01"),
            ] {
                encode_bytes_field(21, &encode_string_map_entry(key, value), &mut point);
            }
        }
        encode_bytes_field(20, &point, &mut sample);
        encode_bytes_field(20, &sample, &mut batch);
    }
    batch
}

/// Synthetic `ExportTraceServiceRequest` with one valid span.
pub fn build_otel_trace_payload(i: u64) -> Vec<u8> {
    let timestamp = SYNTHETIC_TS_NANOS + i * 60_000_000_000;
    let mut span = Vec::new();
    encode_bytes_field(1, &SYNTHETIC_TRACE_ID, &mut span);
    encode_bytes_field(2, &SYNTHETIC_SPAN_ID, &mut span);
    encode_str_field(5, "GET /api/v1/health", &mut span);
    encode_varint_field(6, 2, &mut span); // SPAN_KIND_SERVER
    encode_fixed64_field(7, timestamp, &mut span);
    encode_fixed64_field(8, timestamp + 12_500_000, &mut span);
    encode_bytes_field(9, &encode_kv_string("http.method", "GET"), &mut span);
    encode_bytes_field(
        9,
        &encode_kv_string("http.route", "/api/v1/health"),
        &mut span,
    );

    let mut scope_spans = Vec::new();
    encode_bytes_field(2, &span, &mut scope_spans);

    let mut resource = Vec::new();
    encode_bytes_field(
        1,
        &encode_kv_string("service.name", &format!("edge-{i:04}.example.com")),
        &mut resource,
    );

    let mut resource_spans = Vec::new();
    encode_bytes_field(1, &resource, &mut resource_spans);
    encode_bytes_field(2, &scope_spans, &mut resource_spans);

    let mut req = Vec::new();
    encode_bytes_field(1, &resource_spans, &mut req);
    req
}

/// Synthetic NetFlow `FlowMessage` protobuf payload (RFC 5737 + RFC 7042).
pub fn build_flow_message_payload(i: u64) -> Vec<u8> {
    let mut flow = Vec::new();
    encode_varint_field(1, 3, &mut flow); // type = NETFLOW_V9
    encode_varint_field(3, 1, &mut flow); // sampling_rate
    encode_bytes_field(6, &[192, 0, 2, 10], &mut flow); // src_addr
    encode_bytes_field(7, &[198, 51, 100, 20], &mut flow); // dst_addr
    encode_varint_field(9, 1280, &mut flow); // bytes
    encode_varint_field(10, 10, &mut flow); // packets
    encode_bytes_field(11, &[203, 0, 113, 30], &mut flow); // sampler_address
    encode_varint_field(14, 64496, &mut flow); // src_as
    encode_varint_field(15, 64497, &mut flow); // dst_as
    encode_varint_field(18, 1 + i * 2, &mut flow); // in_if
    encode_varint_field(19, 2 + i * 2, &mut flow); // out_if
    encode_varint_field(20, 6, &mut flow); // proto = TCP
    encode_varint_field(21, 51420, &mut flow); // src_port
    encode_varint_field(22, 443, &mut flow); // dst_port
    encode_varint_field(27, 0x00_00_5e_00_53_01, &mut flow); // src_mac
    encode_varint_field(28, 0x00_00_5e_00_53_02, &mut flow); // dst_mac
    encode_varint_field(102, 64496, &mut flow);
    encode_varint_field(102, 64497, &mut flow);
    encode_varint_field(101, 4259840, &mut flow);
    encode_varint_field(110, SYNTHETIC_TS_NANOS, &mut flow); // time_received_ns
    encode_varint_field(111, SYNTHETIC_TS_NANOS - 1_000_000, &mut flow); // time_flow_start_ns
    encode_varint_field(112, SYNTHETIC_TS_NANOS, &mut flow); // time_flow_end_ns
    flow
}

/// Encodes multiple `FlowMessage` payloads into a `FlowBatch` protobuf envelope.
pub fn build_flow_batch_payload(frames: &[Vec<u8>]) -> Vec<u8> {
    let mut batch = Vec::new();
    for frame in frames {
        encode_bytes_field(1, frame, &mut batch);
    }
    batch
}

// ---------------------------------------------------------------------------
// Synthetic SnapshotRegistry builder
// ---------------------------------------------------------------------------

fn manifest_for(name: SnapshotName, payload: &[u8]) -> SnapshotManifest {
    SnapshotManifest {
        name: name.as_str().to_owned(),
        version: 1,
        sha256: sha256_hex(payload),
        published_at_ns: SYNTHETIC_TS_NANOS as i64,
        storage: SnapshotStorage::Kv {
            bucket: "SERVICERADAR_WRITER_SNAPSHOTS".to_owned(),
            key: name.as_str().to_owned(),
        },
    }
}

pub const INVENTORY_EVENT: &[u8] = br#"{
    "id":"019b1000-177b-7817-8d1e-b0b6f4fbc340","time":1765500000123,
    "log_name":"signals.analytics.inventory.vulnerability_assessment",
    "class_uid":2002,"category_uid":2,"type_uid":200202,"activity_id":2,
    "device":{"uid":"sr:dev-1"},"unmapped":{
        "signal_type":"inventory","event_type":"vulnerability_assessment",
        "assessment_status":"active","assessment":"confirmed","disposition":"affected",
        "finding_status":"open","package":{"identity_key":"pkg-a"},"cve_id":"CVE-2026-0001"
    }
}"#;

pub fn event_payload(prefix: &str) -> Vec<u8> {
    let mut attributes = serde_json::Map::new();
    for i in 0..32 {
        attributes.insert(format!("{prefix}{i}"), serde_json::json!(i));
    }
    let mut payload = br#"{"id":"example","log_name":"events.ocsf.example","class_uid":2004,"category_uid":2,"type_uid":200401,"activity_id":1,"message":"accepted connection","device":{"note":"\"example\"\n\uD83D\uDE80","port":443,"active":true},"unmapped":{"log_attributes":"#.to_vec();
    serde_json::to_writer(&mut payload, &attributes).unwrap();
    payload.extend_from_slice(b"}}");
    payload
}

pub fn build_synthetic_snapshots() -> SnapshotRegistry {
    snapshots_with_settings(br#"{"candidate_inline_max_bytes":1280}"#)
}

pub fn snapshots_with_settings(settings: &[u8]) -> SnapshotRegistry {
    let reg = SnapshotRegistry::new();
    reg.apply_snapshot_bytes(&manifest_for(SnapshotName::Settings, settings), settings)
        .unwrap();
    let rules = br#"{"event_rules":[
        {"rule_id":"019b1000-0000-7000-8000-000000000017","enabled":true,"signal":"event",
         "priority":44,"name":"causal_prediction_health_finding",
         "match":{"subject_prefix":"signals.analytics.predictions",
            "attribute_equals":{"signal_type":"prediction","event_type":["anomaly","anomaly_detection"],
                "anomaly.state":["anomaly_open","anomaly_update","anomaly_drift_open","anomaly_drift_update","open","anomalous"]},
            "recovery":{"subject_prefix":"signals.analytics.predictions",
                "attribute_equals":{"signal_type":"prediction","event_type":["anomaly","anomaly_detection"],
                    "anomaly.state":["anomaly_clear","anomaly_drift_clear","clear","cleared","inactive"]}}},
         "group_by":["device","anomaly.series_key"]},
        {"rule_id":"019b1000-0000-7000-8000-000000000018","enabled":true,"signal":"event",
         "priority":45,"name":"endpoint_inventory_vulnerability",
         "match":{"subject_prefix":"signals.analytics.inventory.vulnerability_assessment",
            "attribute_equals":{"signal_type":"inventory","event_type":"vulnerability_assessment",
                "assessment_status":"active","assessment":"confirmed","disposition":"affected","finding_status":"open"},
            "recovery":{"subject_prefix":"signals.analytics.inventory.vulnerability_assessment",
                "attribute_equals":{"signal_type":"inventory","event_type":"vulnerability_assessment","finding_status":"resolved"}}},
         "group_by":["device","package.identity_key","cve_id"]},
        {"rule_id":"019b1000-0000-7000-8000-000000000013","enabled":true,"signal":"event",
         "match":{"body_contains":"accepted connection","subject_prefix":"events."},"group_by":["port","active"]},
        {"rule_id":"019b1000-0000-7000-8000-000000000015","enabled":true,"signal":"event",
         "match":{"subject_prefix":"events."},"group_by":["absent"]}],"log_rules":[
        {"rule_id":"019b1000-0000-7000-8000-000000000016","enabled":true,"signal":"log",
         "match":{"attribute_equals":{"event_type":"other"}}},
        {"rule_id":"019b1000-0000-7000-8000-000000000011","enabled":true,"signal":"log",
         "alert":{"title":"{subject}"},"match":{"severity_number_min":9,"attribute_equals":{"region":"example"},"service_name":["s\u00fdslog.example.com","snmptrapd.example.com"],"body_contains":"accepted connection"},"group_by":["service_name"]}],"metric_rules":[
        {"rule_id":"019b1000-0000-7000-8000-000000000012","enabled":true,"signal":"metric",
         "match":{"metric_name":"system.cpu.utilization","metric_type":"gauge","unit":["1",null],
                  "attribute_equals":{"tags.host":"host01.example.com"},
                  "device_id":"00000000-0000-4000-8000-000000000001","metadata_equals":{"region":"example"},
                  "condition":{"threshold":0,"comparison":"GT"}},"group_by":["metric_name","device_id"]}
    ],"promotion_rules":[
        {"rule_id":"019b1000-0000-7000-8000-000000000014",
         "match":{"subject_prefix":"logs.normalized.","severity_number_min":9,"attribute_equals":{"region":"example"},"service_name":"s\u00fdslog.example.com","body_contains":"kelvin"},
         "event":{"alert":true,"metadata":{"category":"example"}}}
    ]}"#;
    reg.apply_snapshot_bytes(&manifest_for(SnapshotName::RuleSet, rules), rules)
        .unwrap();

    let mut oui_entries = BTreeMap::new();
    oui_entries.insert("00:00:5E".to_owned(), "IANA-Example-Vendor".to_owned());
    let oui_raw = serde_json::to_vec(&RawOuiTableSnapshot {
        entries: oui_entries,
    })
    .unwrap();
    reg.oui_table
        .apply_json(
            &manifest_for(SnapshotName::OuiTable, &oui_raw),
            &oui_raw,
            OuiTableSnapshot::from_raw,
        )
        .unwrap();

    let attr_raw = serde_json::to_vec(&RawDeviceAttributionSnapshot {
        addresses: vec![ConfirmedAddressEntry {
            partition: "default".to_owned(),
            ip: "192.0.2.10".to_owned(),
            device_uid: "00000000-0000-4000-8000-000000000001".to_owned(),
            confirmed: true,
        }],
        agents: vec![AgentAttributionEntry {
            agent_id: "agent-example-01".to_owned(),
            device_uid: "00000000-0000-4000-8000-000000000001".to_owned(),
        }],
        interfaces: vec![],
        identifiers: Default::default(),
        plugin_assignments: vec![],
    })
    .unwrap();
    reg.device_attribution
        .apply_json(
            &manifest_for(SnapshotName::DeviceAttribution, &attr_raw),
            &attr_raw,
            DeviceAttributionSnapshot::from_raw,
        )
        .unwrap();

    let rules_raw = serde_json::to_vec(&RawFlowAppRulesSnapshot {
        rules: vec![RawFlowAppRule {
            name: "https-example".to_owned(),
            app_name: "https".to_owned(),
            priority: 100,
            protocol: Some(6),
            dst_port: Some(443),
            src_port: None,
            partition: None,
            src_cidr: Some("192.0.2.0/24".to_owned()),
            dst_cidr: Some("198.51.100.0/24".to_owned()),
        }],
    })
    .unwrap();
    reg.flow_app_rules
        .apply_json(
            &manifest_for(SnapshotName::FlowAppRules, &rules_raw),
            &rules_raw,
            FlowAppRulesSnapshot::from_raw,
        )
        .unwrap();

    let tries_raw = serde_json::to_vec(&RawNetworkTriesSnapshot {
        prefix_tag_enrichment_enabled: true,
        geo_tag_derivation_enabled: false,
        providers: vec![ProviderPrefixEntry {
            cidr: "198.51.100.0/24".to_owned(),
            provider: "example-transit".to_owned(),
        }],
        prefix_tags: vec![PrefixTagEntry {
            cidr: "192.0.2.0/24".to_owned(),
            tags: vec!["lab".to_owned(), "synthetic".to_owned()],
        }],
        geo: vec![GeoPrefixEntry {
            cidr: "203.0.113.0/24".to_owned(),
            geo: GeoEntry {
                country_code: Some("ZZ".to_owned()),
                region: Some("TEST".to_owned()),
                city: Some("Exampleville".to_owned()),
                asn: Some(64496),
                lat: Some(0.0),
                lon: Some(0.0),
            },
        }],
    })
    .unwrap();
    reg.network_tries
        .apply_json(
            &manifest_for(SnapshotName::NetworkTries, &tries_raw),
            &tries_raw,
            NetworkTriesSnapshot::from_raw,
        )
        .unwrap();

    reg
}

pub fn prealloc_sinks(format: SinkFormat) -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, format, 256 * 1024, 2048))
        .collect()
}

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

//! Synthetic payload and snapshot builders for Gate W1 Criterion benchmarks.

use std::collections::BTreeMap;

use serviceradar_telemetry_writer::arena::{SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::TableId;
use snapshot_client::{
    AgentAttributionEntry, ConfirmedAddressEntry, DeviceAttributionSnapshot, FlowAppRulesSnapshot,
    OuiTableSnapshot, RawDeviceAttributionSnapshot, RawFlowAppRule, RawFlowAppRulesSnapshot,
    RawOuiTableSnapshot, SnapshotManifest, SnapshotName, SnapshotRegistry, SnapshotStorage,
    sha256_hex,
};

pub const SYNTHETIC_TS_MICROS: i64 = 1_768_478_400_123_456;
const SYNTHETIC_TS_NANOS: u64 = 1_768_478_400_123_456_000;
const SYNTHETIC_TRACE_ID: [u8; 16] = [
    0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xa0, 0xb0, 0xc0, 0xd0, 0xe0, 0xf0, 0x01,
];
const SYNTHETIC_SPAN_ID: [u8; 8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88];

#[path = "../../fixtures/wire.rs"]
mod wire;
use wire::*;

pub fn build_otlp_logs_payload(service: &str, body: &str, source_ip: &str, count: u64) -> Vec<u8> {
    let mut log_rec = Vec::new();

    encode_varint_field(2, 9, &mut log_rec);
    encode_str_field(3, "INFO", &mut log_rec);
    let mut body_val = Vec::new();
    encode_str_field(1, body, &mut body_val);
    encode_bytes_field(5, &body_val, &mut log_rec);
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
    encode_bytes_field(9, &SYNTHETIC_TRACE_ID, &mut log_rec);
    encode_bytes_field(10, &SYNTHETIC_SPAN_ID, &mut log_rec);
    encode_fixed64_field(11, SYNTHETIC_TS_NANOS, &mut log_rec);

    let mut scope_logs = Vec::new();
    let common = log_rec.len();
    for i in 0..count {
        log_rec.truncate(common);
        encode_fixed64_field(1, SYNTHETIC_TS_NANOS + i * 1_000, &mut log_rec);
        encode_bytes_field(2, &log_rec, &mut scope_logs);
    }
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

pub fn build_metric_batch_payload(point_count: usize) -> Vec<u8> {
    let mut resource = Vec::new();
    encode_str_field(1, "agent-example-01", &mut resource);
    encode_str_field(2, "gateway-example-01", &mut resource);
    encode_str_field(3, "default", &mut resource);
    encode_str_field(4, "sysmon", &mut resource);
    encode_str_field(7, "192.0.2.10", &mut resource);
    encode_str_field(8, "192.0.2.10", &mut resource);
    encode_str_field(9, "00000000-0000-4000-8000-000000000001", &mut resource);

    let mut metric = Vec::new();
    encode_str_field(1, "system.cpu.utilization", &mut metric);
    encode_str_field(2, "gauge", &mut metric);
    encode_varint_field(3, 1, &mut metric);
    encode_str_field(6, "1", &mut metric);
    encode_bytes_field(
        30,
        &encode_string_map_entry("host", "host01.example.com"),
        &mut metric,
    );
    for i in 0..point_count {
        let mut pt = Vec::new();
        encode_f64_field(1, 0.25 + (i as f64) * 0.001, &mut pt);
        encode_varint_field(4, SYNTHETIC_TS_NANOS + (i as u64) * 1_000_000, &mut pt);
        encode_bytes_field(
            20,
            &encode_string_map_entry("core", &i.to_string()),
            &mut pt,
        );
        encode_bytes_field(20, &pt, &mut metric);
    }

    let mut batch = Vec::new();
    encode_str_field(1, "serviceradar.metric.v1", &mut batch);
    encode_bytes_field(2, &resource, &mut batch);
    encode_varint_field(6, SYNTHETIC_TS_NANOS, &mut batch);
    encode_bytes_field(20, &metric, &mut batch);
    batch
}

pub fn build_otel_trace_payload() -> Vec<u8> {
    let mut span = Vec::new();
    encode_bytes_field(1, &SYNTHETIC_TRACE_ID, &mut span);
    encode_bytes_field(2, &SYNTHETIC_SPAN_ID, &mut span);
    encode_str_field(5, "GET /api/v1/health", &mut span);
    encode_varint_field(6, 2, &mut span);
    encode_fixed64_field(7, SYNTHETIC_TS_NANOS, &mut span);
    encode_fixed64_field(8, SYNTHETIC_TS_NANOS + 5_000_000, &mut span);

    let mut scope_spans = Vec::new();
    encode_bytes_field(2, &span, &mut scope_spans);

    let mut resource = Vec::new();
    encode_bytes_field(
        1,
        &encode_kv_string("service.name", "edge-api.example.com"),
        &mut resource,
    );

    let mut resource_spans = Vec::new();
    encode_bytes_field(1, &resource, &mut resource_spans);
    encode_bytes_field(2, &scope_spans, &mut resource_spans);

    let mut req = Vec::new();
    encode_bytes_field(1, &resource_spans, &mut req);
    req
}

pub fn build_flow_message_payload() -> Vec<u8> {
    let mut flow = Vec::new();
    encode_varint_field(1, 3, &mut flow);
    encode_varint_field(3, 1, &mut flow);
    encode_bytes_field(6, &[192, 0, 2, 10], &mut flow);
    encode_bytes_field(7, &[198, 51, 100, 20], &mut flow);
    encode_varint_field(9, 2048, &mut flow);
    encode_varint_field(10, 16, &mut flow);
    encode_bytes_field(11, &[203, 0, 113, 30], &mut flow);
    encode_varint_field(14, 64496, &mut flow);
    encode_varint_field(15, 64497, &mut flow);
    encode_varint_field(18, 1, &mut flow);
    encode_varint_field(19, 2, &mut flow);
    encode_varint_field(20, 6, &mut flow);
    encode_varint_field(21, 51420, &mut flow);
    encode_varint_field(22, 443, &mut flow);
    encode_varint_field(27, 0x00_00_5e_00_53_01, &mut flow);
    encode_varint_field(28, 0x00_00_5e_00_53_02, &mut flow);
    encode_varint_field(110, SYNTHETIC_TS_NANOS, &mut flow);
    flow
}

pub fn build_pdns_ocsf_protobuf() -> Vec<u8> {
    let mut event = serde_json::json!({
        "id": "019bc18c-0a00-7000-8000-000000000010",
        "time": "2026-01-15T12:00:00.123456Z",
        "class_uid": 4003,
        "category_uid": 4,
        "type_uid": 400301,
        "activity_id": 1,
        "severity_id": 1,
        "severity": "Informational",
        "source": "powerdns.example.com",
        "src_endpoint_ip": "192.0.2.10",
        "message": "query host01.example.com A NOERROR",
        "status": "Success",
        "status_id": 1
    });
    addon_sdk::ocsf::encode(std::mem::take(event.as_object_mut().unwrap()))
}

pub fn build_pdns_nested() -> Vec<u8> {
    let mut event = serde_json::json!({
        "id": "019bc18c-0a00-7000-8000-000000000021",
        "time": SYNTHETIC_TS_NANOS, "class_uid": 4003, "category_uid": 4,
        "type_uid": 400302, "activity_id": 2, "severity_id": 1, "status_id": 1,
        "log_name": "pdns.ocsf", "log_provider": "dns.example.org",
        "message": "query api.example.org A NOERROR",
        "device": {"name":"dns.example.org"}, "actor": {}, "observables": [],
        "src_endpoint":{"ip":"192.0.2.11","port":50011},
        "dst_endpoint":{"ip":"198.51.100.53","port":53},
        "query":{"hostname":"api.example.org","type":"A"},
        "metadata":{"product":{"name":"DNS"},"event_type":"response"},
        "unmapped":{"answers":[{"address":"203.0.113.8","ttl":120}],"cached":true}
    });
    addon_sdk::ocsf::encode(std::mem::take(event.as_object_mut().unwrap()))
}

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

pub fn build_snapshots() -> SnapshotRegistry {
    let reg = SnapshotRegistry::new();
    let mut oui_entries = BTreeMap::new();
    oui_entries.insert("00:00:5E".to_owned(), "IANA-Example-Vendor".to_owned());
    let oui_raw = serde_json::to_vec(&RawOuiTableSnapshot {
        entries: oui_entries,
    })
    .unwrap();
    let _ = reg.oui_table.apply_json(
        &manifest_for(SnapshotName::OuiTable, &oui_raw),
        &oui_raw,
        OuiTableSnapshot::from_raw,
    );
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
    let _ = reg.device_attribution.apply_json(
        &manifest_for(SnapshotName::DeviceAttribution, &attr_raw),
        &attr_raw,
        DeviceAttributionSnapshot::from_raw,
    );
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
    let _ = reg.flow_app_rules.apply_json(
        &manifest_for(SnapshotName::FlowAppRules, &rules_raw),
        &rules_raw,
        FlowAppRulesSnapshot::from_raw,
    );
    reg
}

pub fn prealloc_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 256 * 1024, 2048))
        .collect()
}

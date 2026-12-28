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

//! Manifest schema, parsing helpers, and synthetic snapshot builder for parity oracle tests.

use std::collections::BTreeMap;

use serde::Deserialize;
use serviceradar_telemetry_proto::state_input::Payload as StatePayload;
use serviceradar_telemetry_writer::arena::{CSV_COLUMN_SEP, CSV_ROW_DELIM};
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::MessageView;
use snapshot_client::{
    AgentAttributionEntry, AxisEventRule, AxisMqttSnapshot, ConfirmedAddressEntry,
    DeviceAttributionSnapshot, FlowAppRulesSnapshot, MqttDeviceAttribution, NetworkTriesSnapshot,
    OuiTableSnapshot, RawAxisMqttSnapshot, RawDeviceAttributionSnapshot, RawFlowAppRule,
    RawFlowAppRulesSnapshot, RawNetworkTriesSnapshot, RawOuiTableSnapshot, SnapshotManifest,
    SnapshotName, SnapshotRegistry, SnapshotStorage, sha256_hex,
};

const MANIFEST_JSON: &str = include_str!("../../fixtures/oracle/manifest.json");
pub const SYNTHETIC_TS_MICROS: i64 = 1_768_478_400_123_456;
pub const SYNTHETIC_TS_NANOS: u64 = 1_768_478_400_123_456_000;

#[derive(Debug, Deserialize)]
pub struct OracleManifest {
    pub schema_version: u32,
    pub synthetic_only: bool,
    pub deterministic_id_vectors: DeterministicIdVectors,
    pub cases: Vec<OracleCase>,
}

#[derive(Debug, Deserialize)]
pub struct DeterministicIdVectors {
    pub deterministic_v7_log_seed: String,
    pub deterministic_v7_log_ts_a_ms: u64,
    pub deterministic_v7_log_expected_a: String,
    pub deterministic_v7_log_ts_b_ms: u64,
    pub deterministic_v7_log_expected_b: String,
    pub deterministic_v7_evt_seed: String,
    pub deterministic_v7_evt_ts_ms: u64,
    pub deterministic_v7_evt_expected: String,
    pub key_id_parts: Vec<Option<String>>,
    pub key_id_expected_sha256: String,
    pub otlp_attributes_hash_v2: OtlpHashVector,
    pub promotion_alert_fire_key: FireKeyVector,
    pub valid_trace_id_hex: String,
    pub valid_span_id_hex: String,
}

#[derive(Debug, Deserialize)]
pub struct OtlpHashVector {
    pub canonical_attrs: String,
    pub service_instance: String,
    pub scope_name: String,
    pub expected_md5_hex: String,
}

#[derive(Debug, Deserialize)]
pub struct FireKeyVector {
    pub ts_ms: u64,
    pub rule_id: String,
    pub event_id: String,
    pub expected_uuid: String,
    pub embedded_event_id_v7: String,
    pub expected_for_embedded_v7: String,
    pub oracle_ts_ms: u64,
    pub oracle_rule_id: String,
    pub oracle_event_id: String,
    pub oracle_expected_uuid: String,
}

#[derive(Debug, Deserialize)]
pub struct OracleCase {
    pub published_at_us: Option<i64>,
    pub stored_at_us: Option<i64>,
    pub expected_created_at: Option<String>,
    pub id: String,
    pub family: String,
    pub dataset: String,
    pub subject: String,
    pub stream: String,
    pub nats_msg_id: Option<String>,
    pub log_schema: Option<String>,
    pub starrocks_enabled: bool,
    pub encoding: String,
    #[serde(default)]
    pub payload: serde_json::Value,
    #[serde(default)]
    pub payload_raw: Option<String>,
    #[serde(default)]
    pub rules: Vec<serde_json::Value>,
    pub alert: Option<bool>,
    pub limit: Option<usize>,
    pub expected: ExpectedOutcome,
}

#[derive(Debug, Deserialize)]
pub struct ExpectedOutcome {
    pub outcome: String,
    #[serde(default)]
    pub tables: Vec<ExpectedTable>,
    #[serde(default)]
    pub d10_no_redaction: bool,
    #[serde(default)]
    pub promotion_rule_id: Option<String>,
    #[serde(default)]
    pub candidates: Vec<serde_json::Value>,
    #[serde(default)]
    pub state_inputs: Vec<String>,
    #[serde(default)]
    pub publishes: Vec<serde_json::Value>,
}

#[derive(Debug, Deserialize)]
pub struct ExpectedTable {
    pub table: String,
    pub column_count: Option<usize>,
    pub rows: Vec<BTreeMap<String, String>>,
}

pub fn parse_dataset(raw: &str) -> DatasetId {
    match raw {
        "logs" => DatasetId::Logs,
        "snmp_traps" => DatasetId::SnmpTraps,
        "metrics" => DatasetId::Metrics,
        "otel_metrics" => DatasetId::OtelMetrics,
        "otel_traces" => DatasetId::OtelTraces,
        "flows" => DatasetId::Flows,
        "flow_attribution_observations" => DatasetId::FlowAttributionObservations,
        "flow_attribution_updates" => DatasetId::FlowAttributionUpdates,
        "events" => DatasetId::Events,
        "powerdns" => DatasetId::PowerDns,
        "axis_mqtt" => DatasetId::AxisMqtt,
        "falco" => DatasetId::Falco,
        "rum_beacons" => DatasetId::RumBeacons,
        "availability_transitions" => DatasetId::AvailabilityTransitions,
        "mtr" => DatasetId::Mtr,
        "adhoc_scan" => DatasetId::AdhocScan,
        "exposure_transitions" => DatasetId::ExposureTransitions,
        "exposure_dimensions" => DatasetId::ExposureDimensions,
        "exposure_snapshots" => DatasetId::ExposureSnapshots,
        "trivy" => DatasetId::Trivy,
        "k8s_nodes" => DatasetId::K8sNodes,
        "k8s_public_endpoints" => DatasetId::K8sPublicEndpoints,
        "bmp_router_state" => DatasetId::BmpRouterState,
        "analytics_signals" => DatasetId::AnalyticsSignals,
        "edge_record" => DatasetId::EdgeRecord,
        "edge_record_audit" => DatasetId::EdgeRecordAudit,
        "edge_record_recovery" => DatasetId::EdgeRecordRecovery,
        other => panic!("unknown dataset in oracle manifest: {other}"),
    }
}

pub fn parse_table(raw: &str) -> TableId {
    TableId::ALL
        .into_iter()
        .find(|t| t.starrocks_table_name() == raw)
        .unwrap_or_else(|| panic!("unknown table in oracle manifest: {raw}"))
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

pub fn build_oracle_snapshots(case: &OracleCase) -> SnapshotRegistry {
    let reg = SnapshotRegistry::new();
    let grants = br#"{"partitions":{"00000000-0000-4000-8000-000000000099":"default"}}"#;
    reg.apply_snapshot_bytes(&manifest_for(SnapshotName::EdgeGrants, grants), grants)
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

    let tries_raw = serde_json::to_vec(&RawNetworkTriesSnapshot::default()).unwrap();
    reg.network_tries
        .apply_json(
            &manifest_for(SnapshotName::NetworkTries, &tries_raw),
            &tries_raw,
            NetworkTriesSnapshot::from_raw,
        )
        .unwrap();

    let axis_raw = serde_json::to_vec(&RawAxisMqttSnapshot {
        axis_event_rules: vec![AxisEventRule {
            rule_id: "axis-motion-01".to_owned(),
            topic_match: "axis/tns1:RuleEngine/CellMotionDetector/Motion".to_owned(),
            event_type: Some("motion".to_owned()),
            severity_id: Some(2),
        }],
        mqtt_devices: vec![MqttDeviceAttribution {
            client_id: "cam-example-01".to_owned(),
            device_uid: "00000000-0000-4000-8000-000000000002".to_owned(),
            partition: Some("default".to_owned()),
            topic_prefix: Some("axis/".to_owned()),
        }],
    })
    .unwrap();
    reg.axis_mqtt
        .apply_json(
            &manifest_for(SnapshotName::AxisMqtt, &axis_raw),
            &axis_raw,
            AxisMqttSnapshot::from_raw,
        )
        .unwrap();

    if let Some(limit) = case.limit {
        let settings =
            serde_json::to_vec(&serde_json::json!({"candidate_inline_max_bytes":limit})).unwrap();
        reg.apply_snapshot_bytes(&manifest_for(SnapshotName::Settings, &settings), &settings)
            .unwrap();
    }
    let rule_set_raw = serde_json::to_vec(&serde_json::json!({
        "version": 1,
        "event_rules": case.rules.iter().filter(|r| r["signal"] == "event").collect::<Vec<_>>(),
        "log_rules": case.rules.iter().filter(|r| r["signal"] == "log").collect::<Vec<_>>(),
        "metric_rules": case.rules.iter().filter(|r| r["signal"] == "metric").collect::<Vec<_>>(),
        "promotion_rules": [
            {
                "rule_id": "rule-promo-auth-fail-01",
                "name": "Promote SSH Auth Failure",
                "enabled": true,
                "priority": 100,
                "match": {
                    "service_name": "sshd.example.com",
                    "body_contains": "login failed"
                },
                "event": {
                    "class_uid": 3002,
                    "severity_id": 4,
                    "alert": case.alert.unwrap_or(true)
                }
            }
        ]
    }))
    .unwrap();
    reg.rule_set
        .apply_bytes(
            &manifest_for(SnapshotName::RuleSet, &rule_set_raw),
            &rule_set_raw,
            snapshot_client::RuleSetSnapshot::from_bytes,
        )
        .unwrap();

    reg
}

pub fn load_manifest() -> OracleManifest {
    let manifest: OracleManifest =
        serde_json::from_str(MANIFEST_JSON).expect("parse fixtures/oracle/manifest.json");
    assert_eq!(
        manifest.schema_version, 1,
        "unexpected manifest schema_version"
    );
    assert!(
        manifest.synthetic_only,
        "oracle manifest MUST be marked synthetic_only=true"
    );
    manifest
}

fn test_edge_provenance(agent: &str, scope: [u8; 16], sequence: u64) -> String {
    fn field(out: &mut Vec<u8>, b: &[u8]) {
        out.extend_from_slice(&(b.len() as u64).to_be_bytes());
        out.extend_from_slice(b);
    }
    let spool: [u8; 16] = [
        0x01, 0x93, 0x00, 0x00, 0x00, 0x00, 0x70, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x01,
    ];
    let mut raw = Vec::new();
    field(&mut raw, b"serviceradar.edge.transport-provenance");
    raw.extend_from_slice(&1u64.to_be_bytes());
    raw.extend_from_slice(&1u64.to_be_bytes());
    field(&mut raw, &scope);
    field(&mut raw, agent.as_bytes());
    field(&mut raw, &spool);
    raw.extend_from_slice(&sequence.to_be_bytes());
    field(&mut raw, &[0xAB; 32]);
    raw.extend_from_slice(&0u64.to_be_bytes());
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut s = String::new();
    for chunk in raw.chunks(3) {
        let v = chunk
            .iter()
            .enumerate()
            .fold(0u32, |acc, (i, &b)| acc | (u32::from(b) << (16 - 8 * i)));
        for i in 0..=chunk.len() {
            s.push(char::from(ALPHABET[((v >> (18 - 6 * i)) & 63) as usize]));
        }
    }
    s
}

fn oracle_edge_provenance() -> &'static str {
    use std::sync::OnceLock;
    static PROV: OnceLock<String> = OnceLock::new();
    PROV.get_or_init(|| {
        let scope = [0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0x99];
        test_edge_provenance("agent-example-01", scope, 1)
    })
}

pub fn build_msg<'a>(case: &'a OracleCase, payload: &'a [u8], stream_seq: u64) -> MessageView<'a> {
    let edge_transport_provenance = (case.dataset == "edge_record"
        || case.dataset == "edge_record_audit"
        || case.dataset == "edge_record_recovery")
        .then(oracle_edge_provenance);
    let no_agent_headers = edge_transport_provenance.is_some()
        || matches!(case.dataset.as_str(), "k8s_nodes" | "k8s_public_endpoints");
    MessageView {
        subject: &case.subject,
        payload,
        nats_msg_id: case.nats_msg_id.as_deref(),
        stream: &case.stream,
        stream_seq,
        ingest_identity: if no_agent_headers {
            ""
        } else {
            "agent-example-01"
        },
        ingest_agent_id: if no_agent_headers {
            ""
        } else {
            "agent-example-01"
        },
        ingest_partition: if no_agent_headers { "" } else { "default" },
        log_schema: case.log_schema.as_deref(),
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance,
        reply_to: None,
        ruleset_id: None,
        received_at_us: case.published_at_us.unwrap_or(SYNTHETIC_TS_MICROS),
    }
}

pub fn state_payload_token(payload: &StatePayload) -> &'static str {
    match payload {
        StatePayload::ServiceCatalogObservation(_) => "service_catalog_observation",
        StatePayload::PromotionAlertRequest(_) => "promotion_alert_request",
        StatePayload::DeviceSnmpFact(_) => "device_snmp_fact",
        StatePayload::InterfaceHostObservation(_) => "interface_host_observation",
        StatePayload::TraceSummaryRefreshRequest(_) => "trace_summary_refresh_request",
        StatePayload::NetflowInterfaceCacheEntry(_) => "netflow_interface_cache_entry",
        StatePayload::BgpRoutingObservation(_) => "bgp_routing_observation",
        StatePayload::MtrPathObservation(_) => "mtr_path_observation",
        StatePayload::AdhocScanResult(_) => "adhoc_scan_result",
        StatePayload::ExposureDeliveryInput(_) => "exposure_delivery_input",
        StatePayload::TrivyReportInput(_) => "trivy_report_input",
        StatePayload::K8sNodeSnapshotInput(_) => "k8s_node_snapshot_input",
        StatePayload::K8sPublicEndpointsInput(_) => "k8s_public_endpoints_input",
        StatePayload::BmpRouterStateInput(_) => "bmp_router_state_input",
        StatePayload::BmpPeerSessionInput(_) => "bmp_peer_session_input",
        StatePayload::AnalyticsPredictionInput(_) => "analytics_prediction_input",
        StatePayload::AnalyticsInventoryInput(_) => "analytics_inventory_input",
        StatePayload::EdgeRecordLedgerInput(_) => "edge_record_ledger_input",
    }
}

pub fn parse_csv_rows(bytes: &[u8]) -> Vec<Vec<&str>> {
    bytes
        .split(|&b| b == CSV_ROW_DELIM)
        .filter(|rec| !rec.is_empty())
        .map(|rec| {
            rec.split(|&b| b == CSV_COLUMN_SEP)
                .map(|field| std::str::from_utf8(field).expect("CSV field must be valid UTF-8"))
                .collect()
        })
        .collect()
}

pub fn parse_pgcopy_tuples(bytes: &[u8], expected_cols: i16) -> Vec<Vec<Option<&[u8]>>> {
    let mut offset = 0usize;
    let mut tuples = Vec::new();
    while offset < bytes.len() {
        assert!(
            offset + 2 <= bytes.len(),
            "truncated PGCOPY tuple column count at offset {offset}"
        );
        let cols = i16::from_be_bytes([bytes[offset], bytes[offset + 1]]);
        assert_eq!(cols, expected_cols, "PGCOPY tuple column count mismatch");
        offset += 2;
        let mut row = Vec::with_capacity(cols as usize);
        for col_idx in 0..cols {
            assert!(
                offset + 4 <= bytes.len(),
                "truncated PGCOPY field length at col {col_idx}, offset {offset}"
            );
            let len = i32::from_be_bytes([
                bytes[offset],
                bytes[offset + 1],
                bytes[offset + 2],
                bytes[offset + 3],
            ]);
            offset += 4;
            if len == -1 {
                row.push(None);
            } else {
                let len = usize::try_from(len)
                    .unwrap_or_else(|_| panic!("negative PGCOPY field length {len}"));
                assert!(
                    offset + len <= bytes.len(),
                    "truncated PGCOPY field payload at col {col_idx}: need {len} bytes at {offset}/{}",
                    bytes.len()
                );
                row.push(Some(&bytes[offset..offset + len]));
                offset += len;
            }
        }
        tuples.push(row);
    }
    assert_eq!(offset, bytes.len(), "trailing bytes in PGCOPY buffer");
    tuples
}

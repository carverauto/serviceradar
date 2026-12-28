/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

use std::collections::BTreeMap;

use crate::{
    AdhocScanResult, AnalyticsInventoryInput, AnalyticsPredictionInput, BLOCK_COUNT,
    BgpRoutingObservation, BmpPeerSessionInput, BmpRouterStateInput, Candidate, CandidateKind,
    DEFAULT_CANDIDATE_INLINE_MAX_BYTES, DatasetFlushSettings, DeadLetterEnvelope, DeviceSnmpFact,
    EdgeRecordLedgerInput, ExposureDeliveryInput, ExposureDeliveryKind, FlushNotification,
    HeaderEntry, InterfaceHostObservation, K8sNodeSnapshotInput, K8sPublicEndpointsInput,
    MtrPathObservation, NetflowInterfaceCacheEntry, PromotionAlertRequest, ProtoError,
    ServiceCatalogObservation, StateFamily, StateInput, TelemetryWriterSettings,
    TraceSummaryRefreshRequest, TrivyReportInput, block_for_partition, candidate_id_v1,
    decode_from_bytes, encode_to_bytes, fire_key_uuidv7, notify_subject, state_input,
    virtual_partition_for_pair,
};

fn base_state_input(family: StateFamily, payload: state_input::Payload) -> StateInput {
    StateInput {
        family: family as i32,
        contract_version: 1,
        idempotency_key: format!("idem-{}", family.subject_token()),
        block: 17,
        source_stream: "LOGS_V1".to_owned(),
        source_sequence: 42,
        source_subject: "logs.v1.b017.host000001".to_owned(),
        received_at_ns: 1_765_500_000_000_000_000,
        payload: Some(payload),
    }
}

#[test]
fn state_input_round_trips_all_families() {
    let cases = vec![
        base_state_input(
            StateFamily::ServiceCatalog,
            state_input::Payload::ServiceCatalogObservation(ServiceCatalogObservation {
                signal: "logs".to_owned(),
                service_names: vec!["api".to_owned(), "worker".to_owned()],
                seen_at_ns: 1_765_500_000_000_000_001,
            }),
        ),
        base_state_input(
            StateFamily::PromotionAlert,
            state_input::Payload::PromotionAlertRequest(PromotionAlertRequest {
                promotion_rule_id: "promo-1".to_owned(),
                event_id: "evt-1".to_owned(),
                fire_key: fire_key_uuidv7(1_765_500_000_000, "promo-1", "evt-1").to_string(),
                alert_config_json: r#"{"severity":"high"}"#.to_owned(),
                title: "High severity log".to_owned(),
                description: "Synthetic test alert".to_owned(),
                severity: "high".to_owned(),
                severity_id: 4,
                device_uid: "sr:synthetic-dev-000001".to_owned(),
                service_name: "auth".to_owned(),
                event_timestamp_ns: 1_765_500_000_000_000_002,
            }),
        ),
        base_state_input(
            StateFamily::DeviceSnmpFact,
            state_input::Payload::DeviceSnmpFact(DeviceSnmpFact {
                device_uid: "sr:synthetic-dev-000002".to_owned(),
                partition: "default".to_owned(),
                agent_id: "agent-01".to_owned(),
                observed_at_ns: 100,
                facts_json: r#"{"sysName":"host000002.example.com"}"#.to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::InterfaceHostObservation,
            state_input::Payload::InterfaceHostObservation(InterfaceHostObservation {
                device_uid: "sr:synthetic-dev-000002".to_owned(),
                interface_uid: "ifindex:7".to_owned(),
                if_index: 7,
                host_ip: "2001:db8::2".to_owned(),
                host_id: "host-02".to_owned(),
                partition: "default".to_owned(),
                observed_at_ns: 101,
                attributes_json: r#"{"speed":1000}"#.to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::TraceSummaryRefresh,
            state_input::Payload::TraceSummaryRefreshRequest(TraceSummaryRefreshRequest {
                window_start_ns: 1_000,
                window_end_ns: 2_000,
                trace_ids: vec!["00000000000000000000000000000001".to_owned()],
                reason: "ingest".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::NetflowInterfaceCache,
            state_input::Payload::NetflowInterfaceCacheEntry(NetflowInterfaceCacheEntry {
                exporter_ip: "192.0.2.1".to_owned(),
                if_index: 3,
                interface_name: "eth0".to_owned(),
                interface_alias: "uplink".to_owned(),
                device_uid: "sr:synthetic-dev-000003".to_owned(),
                partition: "default".to_owned(),
                observed_at_ns: 102,
                metadata_json: "{}".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::BgpRoutingObservation,
            state_input::Payload::BgpRoutingObservation(BgpRoutingObservation {
                observation_key: "obs-1".to_owned(),
                router_ip: "192.0.2.10".to_owned(),
                peer_ip: "192.0.2.11".to_owned(),
                peer_as: 64503,
                local_as: 64507,
                prefix: "198.51.100.0/24".to_owned(),
                next_hop: "192.0.2.11".to_owned(),
                origin: "igp".to_owned(),
                observed_at_ns: 103,
                event_count: 5,
                metadata_json: "{}".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::MtrPathObservation,
            state_input::Payload::MtrPathObservation(MtrPathObservation {
                trace_id: "mtr-1".to_owned(),
                agent_id: "agent-01".to_owned(),
                partition: "default".to_owned(),
                source_ip: "192.0.2.20".to_owned(),
                target_ip: "198.51.100.20".to_owned(),
                device_uid: "sr:synthetic-dev-000004".to_owned(),
                observed_at_ns: 104,
                hops_json: "[]".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::AdhocScanResult,
            state_input::Payload::AdhocScanResult(AdhocScanResult {
                id: "scan-item-1".to_owned(),
                scan_run_id: "scan-run-1".to_owned(),
                agent_id: "agent-01".to_owned(),
                gateway_id: "gw-01".to_owned(),
                partition: "default".to_owned(),
                target_ip: "192.0.2.30".to_owned(),
                mode: "tcp".to_owned(),
                port: Some(443),
                available: true,
                response_ms: Some(1.25),
                service: "https".to_owned(),
                timestamp_ns: 105,
                trace_json: String::new(),
            }),
        ),
        base_state_input(
            StateFamily::ExposureDelivery,
            state_input::Payload::ExposureDeliveryInput(ExposureDeliveryInput {
                kind: ExposureDeliveryKind::Transitions as i32,
                batch_id: "exp-batch-1".to_owned(),
                bucket_id: 5,
                generation: 2,
                fence_epoch: 9,
                row_count: 100,
                journal_state: "prepared".to_owned(),
                metadata_json: "{}".to_owned(),
                payload_json: br#"{"rows":[]}"#.to_vec(),
            }),
        ),
        base_state_input(
            StateFamily::TrivyReport,
            state_input::Payload::TrivyReportInput(TrivyReportInput {
                report_key: "00000000-0000-7e95-84aa-aea84f94fc12".to_owned(),
                report_kind: "VulnerabilityReport".to_owned(),
                cluster_id: "example-cluster".to_owned(),
                namespace: "default".to_owned(),
                resource_name: "app".to_owned(),
                resource_kind: "Deployment".to_owned(),
                device_uid: "sr:synthetic-dev-000005".to_owned(),
                content_digest: "sha256:0000".to_owned(),
                max_severity: "critical".to_owned(),
                severity_id: 5,
                finding_count: 3,
                observed_at_ns: 106,
                report_fields: vec![10, 3, 10, 1, 97],
                observation_id: "019b1000-177b-7e95-84aa-aea84f94fc1f".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::K8sNodeSnapshot,
            state_input::Payload::K8sNodeSnapshotInput(K8sNodeSnapshotInput {
                cluster_id: "example-cluster".to_owned(),
                snapshot_at_ns: 107,
                node_count: 3,
                snapshot_proto: vec![10, 1, 97],
            }),
        ),
        base_state_input(
            StateFamily::K8sPublicEndpoints,
            state_input::Payload::K8sPublicEndpointsInput(K8sPublicEndpointsInput {
                cluster_id: "example-cluster".to_owned(),
                source: "k8s".to_owned(),
                snapshot_at_ns: 108,
                endpoint_count: 2,
                snapshot_proto: vec![26, 1, 98],
                ingest_partition: "example".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::BmpRouterState,
            state_input::Payload::BmpRouterStateInput(BmpRouterStateInput {
                router_id: "rtr-1".to_owned(),
                router_ip: "192.0.2.40".to_owned(),
                state: "connected".to_owned(),
                collector_id: "bmp-1".to_owned(),
                observed_at_ns: 109,
                stream_sequence: 77,
                event: Some(crate::BmpRouterEvent {
                    router_addr: "192.0.2.40".into(),
                    state: "connected".into(),
                    event: "heartbeat".into(),
                    connection_id: "connection-test".into(),
                    timestamp_ns: 109,
                }),
            }),
        ),
        base_state_input(
            StateFamily::BmpPeerSession,
            state_input::Payload::BmpPeerSessionInput(BmpPeerSessionInput {
                router_id: "rtr-1".to_owned(),
                peer_ip: "192.0.2.41".to_owned(),
                peer_as: 64498,
                session_state: "established".to_owned(),
                confidence: "live".to_owned(),
                observed_at_ns: 110,
                event: Some(crate::BmpPeerEvent {
                    router_addr: "192.0.2.40".into(),
                    peer_addr: "192.0.2.41".into(),
                    peer_asn: 64498,
                    local_asn: Some(64500),
                    reason_code: Some(0),
                    state: "up".into(),
                    connection_id: "connection-test".into(),
                    ..Default::default()
                }),
            }),
        ),
        base_state_input(
            StateFamily::AnalyticsPrediction,
            state_input::Payload::AnalyticsPredictionInput(AnalyticsPredictionInput {
                series_key: "cpu:dev-1".to_owned(),
                transition_kind: "open".to_owned(),
                severity: "high".to_owned(),
                observed_at_ns: 111,
                payload_json: "{}".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::AnalyticsInventory,
            state_input::Payload::AnalyticsInventoryInput(AnalyticsInventoryInput {
                entity_key: "inv:dev-1".to_owned(),
                finding_id: "f-1".to_owned(),
                fence_key: "example-fence".to_owned(),
                version_fence: 12,
                observed_at_ns: 112,
                payload_json: "{}".to_owned(),
            }),
        ),
        base_state_input(
            StateFamily::EdgeRecordLedger,
            state_input::Payload::EdgeRecordLedgerInput(EdgeRecordLedgerInput {
                scope: "edge:agent-01".to_owned(),
                agent_id: "agent-01".to_owned(),
                spool_id: "spool-01".to_owned(),
                sequence: 9,
                event_id: "edge-evt-9".to_owned(),
                digest: "sha256:1111".to_owned(),
                contract: "sweep.observation".to_owned(),
                decoded_payload: Some(vec![1, 2, 3, 4]),
                decoded_contract_type: "serviceradar.edge.v1.SweepObservation".to_owned(),
                headers: vec![HeaderEntry {
                    key: "Sr-Agent-Id".to_owned(),
                    value: "agent-01".to_owned(),
                }],
                semantic_envelope_sha256: "sha256:2222".to_owned(),
            }),
        ),
    ];

    assert_eq!(cases.len(), 18);
    for input in cases {
        input.validate().expect("valid state input");
        let encoded = encode_to_bytes(&input);
        let decoded: StateInput = decode_from_bytes(&encoded).expect("decode state input");
        assert_eq!(decoded, input);
        assert_eq!(
            decoded.payload_family(),
            Some(StateFamily::try_from(input.family).unwrap())
        );
    }
}

#[test]
fn state_input_validation_rejects_mismatches() {
    let mut bad_block = base_state_input(
        StateFamily::ServiceCatalog,
        state_input::Payload::ServiceCatalogObservation(ServiceCatalogObservation::default()),
    );
    bad_block.block = u32::from(BLOCK_COUNT);
    assert!(matches!(
        bad_block.validate(),
        Err(ProtoError::InvalidBlock(128))
    ));

    let mismatch = base_state_input(
        StateFamily::TrivyReport,
        state_input::Payload::ServiceCatalogObservation(ServiceCatalogObservation::default()),
    );
    assert!(matches!(
        mismatch.validate(),
        Err(ProtoError::FamilyPayloadMismatch { .. })
    ));

    let mut missing = base_state_input(
        StateFamily::ServiceCatalog,
        state_input::Payload::ServiceCatalogObservation(ServiceCatalogObservation::default()),
    );
    missing.payload = None;
    assert!(matches!(
        missing.validate(),
        Err(ProtoError::MissingPayload)
    ));
}

#[test]
fn candidate_round_trip_and_validation() {
    let vp = virtual_partition_for_pair("rule-42", "dev:sr:synthetic-dev-000001");
    let block = block_for_partition(vp);
    let cand = Candidate {
        candidate_id: candidate_id_v1("rule-42", "src-seq-100", CandidateKind::Match).to_vec(),
        rule_id: "rule-42".to_owned(),
        rule_revision: 7,
        kind: CandidateKind::Match as i32,
        group_key: "dev:sr:synthetic-dev-000001".to_owned(),
        group_values_json: r#"{"device_uid":"sr:synthetic-dev-000001"}"#.to_owned(),
        block: u32::from(block),
        virtual_partition: u32::from(vp),
        signal_type: "log".to_owned(),
        metric_violation_increment: 1,
        recovery_match: false,
        record_id: "rec-100".to_owned(),
        record_timestamp_ns: 1_765_500_000_000_000_000,
        inline_payload_json: r#"{"severity_id":4}"#.to_owned(),
        truncated_to_reference: false,
        stored_table: "logs".to_owned(),
        stored_record_ref: "logs:rec-100".to_owned(),
        rule_read_fields_json: r#"{"severity_id":4}"#.to_owned(),
        seasonal_disposition: "pass".to_owned(),
    };
    cand.validate().expect("valid candidate");
    let encoded = encode_to_bytes(&cand);
    let decoded: Candidate = decode_from_bytes(&encoded).expect("decode candidate");
    assert_eq!(decoded, cand);
    assert_eq!(decoded.kind_enum(), CandidateKind::Match);

    let mut wrong_block = cand.clone();
    wrong_block.block = (cand.block + 1) % u32::from(BLOCK_COUNT);
    assert!(matches!(
        wrong_block.validate(),
        Err(ProtoError::BlockPartitionMismatch { .. })
    ));

    let mut wrong_id = cand;
    wrong_id.candidate_id = vec![0u8; 8];
    assert!(matches!(
        wrong_id.validate(),
        Err(ProtoError::InvalidCandidateIdLength(8))
    ));
}

#[test]
fn flush_notification_and_dlq_round_trip() {
    let note = FlushNotification {
        dataset: "logs".to_owned(),
        row_count: 500,
        flushed_at_ns: 1_765_500_000_000_000_000,
        replica_id: "writer-0".to_owned(),
        summary_json: r#"{"bytes":65536}"#.to_owned(),
    };
    let decoded_note: FlushNotification = decode_from_bytes(&encode_to_bytes(&note)).unwrap();
    assert_eq!(decoded_note, note);
    assert_eq!(notify_subject("logs"), "notify.v1.logs");

    let dlq = DeadLetterEnvelope {
        source_stream: "LOGS_V1".to_owned(),
        source_subject: "logs.v1.b003.host000001".to_owned(),
        source_sequence: 12345,
        reason: "decode_error".to_owned(),
        error_detail: "invalid protobuf wire tag".to_owned(),
        failed_at_ns: 1_765_500_000_000_000_000,
        headers: vec![
            HeaderEntry {
                key: "Nats-Msg-Id".to_owned(),
                value: "msg-1".to_owned(),
            },
            HeaderEntry {
                key: "X-Custom".to_owned(),
                value: "a".to_owned(),
            },
            HeaderEntry {
                key: "X-Custom".to_owned(),
                value: "b".to_owned(),
            },
        ],
        payload: vec![0xff, 0x00, 0x42],
    };
    let decoded_dlq: DeadLetterEnvelope = decode_from_bytes(&encode_to_bytes(&dlq)).unwrap();
    assert_eq!(decoded_dlq, dlq);
}

#[test]
fn settings_defaults_and_round_trip() {
    let defaults = TelemetryWriterSettings::default();
    assert_eq!(defaults.load_concurrency_min, 1);
    assert_eq!(defaults.load_concurrency_max, 4);
    assert_eq!(
        defaults.candidate_inline_max_bytes,
        DEFAULT_CANDIDATE_INLINE_MAX_BYTES
    );
    assert_eq!(defaults.default_flush_max_rows, 10_000);
    assert_eq!(defaults.default_flush_max_bytes, 8 * 1024 * 1024);
    assert_eq!(defaults.default_flush_max_age_ms, 5_000);
    assert_eq!(defaults.flush_for("logs").max_rows, 10_000);
    assert_eq!(defaults.bucket_count_for("logs"), None);

    let mut bucket_counts = BTreeMap::new();
    bucket_counts.insert("logs".to_owned(), 8);
    bucket_counts.insert("flows".to_owned(), 16);
    let custom = TelemetryWriterSettings {
        version: 3,
        dataset_flush: vec![DatasetFlushSettings {
            dataset: "logs".to_owned(),
            max_rows: 50_000,
            max_bytes: 32 * 1024 * 1024,
            max_age_ms: 2_000,
        }],
        bucket_counts,
        ..defaults
    };
    let decoded: TelemetryWriterSettings = decode_from_bytes(&encode_to_bytes(&custom)).unwrap();
    assert_eq!(decoded, custom);
    assert_eq!(decoded.flush_for("logs").max_rows, 50_000);
    assert_eq!(decoded.flush_for("metrics").max_rows, 10_000);
    assert_eq!(decoded.bucket_count_for("flows"), Some(16));
}

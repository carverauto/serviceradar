use super::*;
use prost::Message;

#[test]
fn attach_signal_schema_ref_populates_record_metadata() {
    let record = pb::TelemetryRecord::default();
    let record = attach_signal_schema_ref(
        record,
        &SignalSchemaRef {
            producer_id: "powerdns".to_owned(),
            producer_version: "0.1.0".to_owned(),
            schema_id: "com.carverauto.powerdns.dns_activity".to_owned(),
            schema_version: "1.0.0".to_owned(),
            display_contract_id: "com.carverauto.powerdns.dns_activity.display".to_owned(),
            display_contract_version: "1.0.0".to_owned(),
            display_contract: "display/dns_activity.display.json".to_owned(),
            signal_type: "event".to_owned(),
            payload_kind: "ocsf_event".to_owned(),
        },
    );

    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_SCHEMA_ID),
        Some(&"com.carverauto.powerdns.dns_activity".to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT),
        Some(&"display/dns_activity.display.json".to_owned())
    );
}

/// An add-on that implements only the required contract (no otlp-relay:v1).
struct RelaylessAddon;

#[async_trait]
impl Addon for RelaylessAddon {
    async fn info(&self) -> anyhow::Result<Info> {
        Ok(Info::default())
    }

    async fn configure(&self, _config_json: &[u8]) -> anyhow::Result<ConfigureResult> {
        Ok(ConfigureResult::default())
    }

    async fn health(&self) -> anyhow::Result<Health> {
        Ok(Health::default())
    }
}

#[test]
fn relay_otlp_defaults_to_unimplemented() {
    let err = RelaylessAddon
        .relay_otlp(Box::pin(tokio_stream::empty()))
        .err()
        .expect("default relay_otlp must reject the call");
    assert_eq!(err.code(), tonic::Code::Unimplemented);
}

#[test]
fn data_capability_streams_default_to_unimplemented() {
    let codes = [
        RelaylessAddon
            .stream_media_digests(Box::pin(tokio_stream::empty()))
            .err()
            .map(|status| status.code()),
        RelaylessAddon
            .relay_records(Box::pin(tokio_stream::empty()))
            .err()
            .map(|status| status.code()),
        RelaylessAddon
            .stream_record_returns(Box::pin(tokio_stream::empty()))
            .err()
            .map(|status| status.code()),
    ];
    assert_eq!(codes, [Some(tonic::Code::Unimplemented); 3]);
}

#[test]
fn otlp_relay_wire_types_match_contract() {
    assert_eq!(pb::TelemetryPayloadKind::OtlpTraces as i32, 3);
    assert_eq!(pb::TelemetryPayloadKind::OtlpLogs as i32, 4);
    assert_eq!(pb::TelemetryPayloadKind::OtlpMetrics as i32, 5);
    assert_eq!(pb::TelemetryPayloadKind::OtlpDerivedMetric as i32, 6);

    let frame = pb::OtlpRelayFrame {
        relay_id: 42,
        batch: Some(
            TelemetryBatchBuilder::new("otel-collector", "default")
                .push_record(pb::TelemetryRecord {
                    payload_kind: pb::TelemetryPayloadKind::OtlpTraces as i32,
                    payload: b"export-request-chunk".to_vec(),
                    ..Default::default()
                })
                .build(),
        ),
    };
    let ack = pb::OtlpRelayAck { acked_relay_id: 42 };
    assert_eq!(ack.acked_relay_id, frame.relay_id);
}

#[test]
fn discovery_record_wraps_an_envelope_under_the_discovery_kind() {
    let envelope = discovery_pb::DiscoveryEnvelope {
        schema: "serviceradar.netprobe.census.v1".to_owned(),
        producer_id: "netprobe".to_owned(),
        observation_scope: "ens18".to_owned(),
        snapshot_id: "ens18-1700000000-1".to_owned(),
        part_index: 0,
        part_count: 1,
        complete: true,
        generated_at_unix_nano: 1_700_000_060_000_000_000,
        dropped_since_last: 0,
        payload: vec![1, 2, 3],
    };

    let record = discovery_record("evt-1", 123, 456, envelope.clone());

    assert_eq!(
        record.payload_kind,
        pb::TelemetryPayloadKind::DiscoveryV1 as i32
    );
    assert_eq!(record.event_time_unix_nano, 123);
    assert_eq!(record.observed_time_unix_nano, 456);

    // The payload is the encoded envelope and nothing else: everything
    // between the add-on and the control plane treats it as opaque bytes.
    let decoded = discovery_pb::DiscoveryEnvelope::decode(record.payload.as_slice())
        .expect("payload is an encoded DiscoveryEnvelope");
    assert_eq!(decoded, envelope);

    // No identity is carried on the record itself. The control plane stamps
    // identity from the authenticated producer.
    assert!(record.metadata.is_empty());
}

#[test]
fn serviceradar_metric_record_wraps_metric_batch() {
    let record = serviceradar_metric_record(
        "evt-1",
        123,
        456,
        metric_pb::MetricBatch {
            resource: Some(metric_pb::MetricResource {
                agent_id: "agent-1".to_owned(),
                service_name: "sample-native-addon".to_owned(),
                service_type: "native-addon".to_owned(),
                attributes: vec![metric_pb::StringMapEntry {
                    key: "rack".to_owned(),
                    value: "rack-7".to_owned(),
                }],
                ..Default::default()
            }),
            ingest_identity: Some(metric_pb::IngestIdentity {
                source: "native-addon".to_owned(),
                producer_id: "sample-native-addon".to_owned(),
                producer_kind: "native-addon".to_owned(),
                ..Default::default()
            }),
            metrics: vec![
                metric_pb::Metric {
                    name: "cpu.temperature_celsius".to_owned(),
                    metric_type: "cpu".to_owned(),
                    kind: metric_pb::MetricKind::Gauge as i32,
                    unit: "Cel".to_owned(),
                    points: vec![metric_pb::MetricPoint {
                        value: 62.5,
                        observed_at_unix_nano: 456,
                        attributes: vec![metric_pb::StringMapEntry {
                            key: "sensor".to_owned(),
                            value: "cpu0".to_owned(),
                        }],
                        ..Default::default()
                    }],
                    ..Default::default()
                },
                metric_pb::Metric {
                    name: "network.bytes_total".to_owned(),
                    metric_type: "interface".to_owned(),
                    kind: metric_pb::MetricKind::Sum as i32,
                    temporality: metric_pb::MetricTemporality::Cumulative as i32,
                    is_monotonic: true,
                    points: vec![metric_pb::MetricPoint {
                        value: 987.0,
                        raw_value: "987".to_owned(),
                        raw_value_type: metric_pb::MetricValueType::Uint64 as i32,
                        observed_at_unix_nano: 456,
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            ],
            ..Default::default()
        },
    );

    assert_eq!(
        record.payload_kind,
        pb::TelemetryPayloadKind::ServiceradarMetrics as i32
    );
    assert_eq!(record.event_id, "evt-1");
    assert_eq!(record.event_time_unix_nano, 123);
    assert_eq!(record.observed_time_unix_nano, 456);

    let decoded =
        metric_pb::MetricBatch::decode(record.payload.as_slice()).expect("metric batch decodes");
    assert_eq!(decoded.schema_version, METRIC_ENVELOPE_SCHEMA_VERSION);
    assert_eq!(
        decoded
            .ingest_identity
            .as_ref()
            .expect("ingest identity")
            .payload_kind,
        METRIC_ENVELOPE_SCHEMA_VERSION
    );
    assert_eq!(
        decoded.resource.as_ref().expect("resource").attributes[0].key,
        "rack"
    );
    assert_eq!(decoded.metrics[0].points[0].attributes[0].value, "cpu0");
    assert_eq!(decoded.metrics[0].kind, metric_pb::MetricKind::Gauge as i32);
    assert_eq!(decoded.metrics[1].kind, metric_pb::MetricKind::Sum as i32);
    assert_eq!(
        decoded.metrics[1].temporality,
        metric_pb::MetricTemporality::Cumulative as i32
    );
    assert!(decoded.metrics[1].is_monotonic);
    assert_eq!(
        decoded.metrics[1].points[0].raw_value_type,
        metric_pb::MetricValueType::Uint64 as i32
    );
}

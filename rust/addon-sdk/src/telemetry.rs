use super::*;
use prost::Message;

/// Convenience builder for `TelemetryBatch` messages.
#[derive(Debug, Clone, Default)]
pub struct TelemetryBatchBuilder {
    batch: pb::TelemetryBatch,
}

impl TelemetryBatchBuilder {
    pub fn new(source_type: impl Into<String>, source_instance: impl Into<String>) -> Self {
        Self {
            batch: pb::TelemetryBatch {
                source: Some(pb::TelemetrySource {
                    source_type: source_type.into(),
                    source_instance: source_instance.into(),
                    metadata: Default::default(),
                }),
                records: Vec::new(),
                counters: None,
            },
        }
    }

    pub fn source_metadata(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        if let Some(source) = &mut self.batch.source {
            source.metadata.insert(key.into(), value.into());
        }
        self
    }

    pub fn counters(mut self, counters: pb::TelemetryCounters) -> Self {
        self.batch.counters = Some(counters);
        self
    }

    pub fn push_record(mut self, record: pb::TelemetryRecord) -> Self {
        self.batch.records.push(record);
        self
    }

    pub fn build(self) -> pb::TelemetryBatch {
        self.batch
    }
}

/// Builds one ServiceRadar-native metric telemetry record.
///
/// The returned record carries an encoded `serviceradar.metric.v1.MetricBatch`
/// payload. Add-ons should use this for non-OTLP metrics; raw OTLP metrics stay
/// on the OTLP relay payload kinds.
pub fn serviceradar_metric_record(
    event_id: impl Into<String>,
    event_time_unix_nano: i64,
    observed_time_unix_nano: i64,
    mut batch: metric_pb::MetricBatch,
) -> pb::TelemetryRecord {
    if batch.schema_version.is_empty() {
        batch.schema_version = METRIC_ENVELOPE_SCHEMA_VERSION.to_owned();
    }
    match &mut batch.ingest_identity {
        Some(identity) if identity.payload_kind.is_empty() => {
            identity.payload_kind = METRIC_ENVELOPE_SCHEMA_VERSION.to_owned();
        }
        None => {
            batch.ingest_identity = Some(metric_pb::IngestIdentity {
                payload_kind: METRIC_ENVELOPE_SCHEMA_VERSION.to_owned(),
                ..Default::default()
            });
        }
        _ => {}
    }

    pb::TelemetryRecord {
        event_id: event_id.into(),
        observed_time_unix_nano,
        event_time_unix_nano,
        payload_kind: pb::TelemetryPayloadKind::ServiceradarMetrics as i32,
        payload: batch.encode_to_vec(),
        metadata: Default::default(),
    }
}

/// Builds one discovery telemetry record: device observations an add-on made
/// about OTHER hosts, bound for the inventory pipeline.
///
/// `schema` selects the decoder and, with it, the identity policy the
/// observations are ingested under. It must be a schema the control plane has
/// registered; an unregistered one is dropped loudly rather than guessed at.
///
/// Nothing in the envelope is trusted for identity. The control plane stamps
/// identity from the authenticated producer, and the source string comes from
/// the registry, so a `producer_id` here is for display and telemetry only.
/// See `ServiceRadar.Edge.Projectors.TelemetryBatch`.
///
/// For a SNAPSHOT (a complete replacement of `observation_scope`), set
/// `snapshot_id` to something that cannot repeat across a producer restart --
/// a process start time works -- so a reassembler can never merge parts of two
/// different snapshots. Leave it empty for an independent event.
#[allow(clippy::too_many_arguments)]
pub fn discovery_record(
    event_id: impl Into<String>,
    event_time_unix_nano: i64,
    observed_time_unix_nano: i64,
    envelope: discovery_pb::DiscoveryEnvelope,
) -> pb::TelemetryRecord {
    pb::TelemetryRecord {
        event_id: event_id.into(),
        observed_time_unix_nano,
        event_time_unix_nano,
        payload_kind: pb::TelemetryPayloadKind::DiscoveryV1 as i32,
        payload: envelope.encode_to_vec(),
        metadata: Default::default(),
    }
}

/// Bounded display/schema reference attached to package telemetry records.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SignalSchemaRef {
    pub producer_id: String,
    pub producer_version: String,
    pub schema_id: String,
    pub schema_version: String,
    pub display_contract_id: String,
    pub display_contract_version: String,
    pub display_contract: String,
    pub signal_type: String,
    pub payload_kind: String,
}

/// Stores a signal schema reference on a telemetry record's metadata map.
pub fn attach_signal_schema_ref(
    mut record: pb::TelemetryRecord,
    signal_schema: &SignalSchemaRef,
) -> pb::TelemetryRecord {
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_PRODUCER_ID,
        &signal_schema.producer_id,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION,
        &signal_schema.producer_version,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_SCHEMA_ID,
        &signal_schema.schema_id,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION,
        &signal_schema.schema_version,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID,
        &signal_schema.display_contract_id,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION,
        &signal_schema.display_contract_version,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT,
        &signal_schema.display_contract,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_SIGNAL_TYPE,
        &signal_schema.signal_type,
    );
    insert_if_present(
        &mut record.metadata,
        SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND,
        &signal_schema.payload_kind,
    );
    record
}

fn insert_if_present(
    metadata: &mut std::collections::HashMap<String, String>,
    key: &str,
    value: &str,
) {
    if !value.is_empty() {
        metadata.insert(key.to_owned(), value.to_owned());
    }
}

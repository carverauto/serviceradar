//! Inspect the rows and state projected by the production Rust writer from
//! each JetStream delivery. No test-only decoder sits between the two services.

use serde_json::Value;
use serviceradar_telemetry_proto::state_input::Payload;
use serviceradar_telemetry_writer::arena::{ScratchArena, SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::TableId;
use serviceradar_telemetry_writer::transforms::control_signals::{
    transform_analytics_signals, transform_bmp_router_state,
};
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs,
};
use snapshot_client::SnapshotRegistry;

pub(super) fn project(subject: &str, payload: &[u8], seq: u64) -> Value {
    assert!(
        serde_json::from_slice::<Value>(payload).is_err(),
        "JSON on {subject}"
    );
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "ARANCINI_CAUSAL",
        stream_seq: seq,
        ingest_identity: "core",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_750_000_000_000_000,
    };
    let registry = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &registry,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::default();
    let mut sinks = [TableId::BmpRoutingEvents, TableId::Events]
        .map(|table| TableRowSink::new(table, SinkFormat::StarRocksNdJson, 4096, 16));
    if subject.starts_with("arancini.routers.") {
        let outcome =
            transform_bmp_router_state(&msg, &ctx, &mut arena, &mut sinks, &mut outputs).unwrap();
        assert_eq!(outcome, TransformOutcome::Stored);
        assert_eq!(outputs.state_inputs.len(), 1);
        let Some(Payload::BmpRouterStateInput(input)) = outputs.state_inputs[0].payload.as_ref()
        else {
            panic!("missing router state")
        };
        assert_eq!(input.stream_sequence, seq);
        assert!(input.observed_at_ns > 0);
        return serde_json::to_value(input.event.as_ref().unwrap()).unwrap();
    }
    let outcome =
        transform_analytics_signals(&msg, &ctx, &mut arena, &mut sinks, &mut outputs).unwrap();
    assert_eq!(outcome, TransformOutcome::Stored, "{subject}");
    assert_eq!(sinks[0].row_count(), 1);
    assert_eq!(sinks[1].row_count(), 1);
    let mut row: Value = serde_json::from_slice(sinks[0].bytes()).unwrap();
    let metadata = row["metadata"].take();
    assert_eq!(row["peer_ip"], metadata["peer_addr"]);
    assert_eq!(row["router_ip"], metadata["router_addr"]);
    if subject.starts_with("arancini.peers.") {
        assert_eq!(outputs.state_inputs.len(), 1);
        let Some(Payload::BmpPeerSessionInput(input)) = outputs.state_inputs[0].payload.as_ref()
        else {
            panic!("missing peer state")
        };
        let event = input.event.as_ref().unwrap();
        assert_eq!(metadata["connection_id"], event.connection_id);
        assert_eq!(metadata["peer_asn"], input.peer_as);
        assert_eq!(event.timestamp_ns, input.observed_at_ns);
    } else {
        assert!(subject.starts_with("arancini.updates."));
        assert!(outputs.state_inputs.is_empty());
        assert_eq!(
            row["event_type"],
            if metadata["announced"] == true {
                "route_update"
            } else {
                "route_withdraw"
            }
        );
    }
    metadata
}

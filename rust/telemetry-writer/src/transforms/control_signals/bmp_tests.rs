use super::{transform_analytics_signals, transform_bmp_router_state};
use crate::arena::{ScratchArena, SinkFormat, TableRowSink};
use crate::tables::TableId;
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};
use prost::Message;
use serde_json::Value;
use serviceradar_telemetry_proto::{BmpPeerEvent, BmpRouterEvent, state_input::Payload};
use snapshot_client::SnapshotRegistry;
#[path = "../../../fixtures/bmp.rs"]
mod fixture;
use fixture::observed_ns;
pub(super) use fixture::route;

fn base_msg<'a>(subject: &'a str, payload: &'a [u8]) -> MessageView<'a> {
    MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "EVENTS",
        stream_seq: 42,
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
    }
}

pub(super) fn peer(state: &str) -> Vec<u8> {
    BmpPeerEvent {
        router_addr: "192.0.2.1".into(),
        peer_addr: "198.51.100.2".into(),
        peer_type: "rd".into(),
        peer_distinguisher: "42".into(),
        peer_bgp_id: "192.0.2.3".into(),
        peer_asn: 64496,
        local_asn: Some(64501),
        state: state.into(),
        reason_code: (state == "down").then_some(0),
        reason: (state == "down").then(|| "reserved".to_owned()),
        connection_id: "link-example".into(),
        timestamp_ns: observed_ns(),
    }
    .encode_to_vec()
}

fn run(subject: &str, payload: &[u8]) -> (TransformOutcome, TransformOutputs, Vec<TableRowSink>) {
    let registry = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &registry,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut outputs = TransformOutputs::default();
    let mut sinks = [TableId::BmpRoutingEvents, TableId::Events]
        .into_iter()
        .map(|id| TableRowSink::new(id, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect::<Vec<_>>();
    let transform = if subject.starts_with("arancini.routers.") {
        transform_bmp_router_state
    } else {
        transform_analytics_signals
    };
    let result = transform(
        &base_msg(subject, payload),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut outputs,
    )
    .unwrap();
    (result, outputs, sinks)
}

#[test]
fn unaligned_message_preserves_attributes_and_reuses_the_event_id() {
    let mut bytes = vec![0];
    bytes.extend_from_slice(&route(true));
    let read = || {
        let (outcome, outputs, sinks) = run("arancini.updates.router.64496.ipv4", &bytes[1..]);
        assert_eq!(outcome, TransformOutcome::Stored);
        assert!(outputs.state_inputs.is_empty());
        let bmp: Value = serde_json::from_slice(sinks[0].bytes()).unwrap();
        let event: Value = serde_json::from_slice(sinks[1].bytes()).unwrap();
        assert_eq!(bmp["id"], event["id"]);
        assert_eq!(bmp["prefix"], "192.0.2.0/24");
        let metadata = &bmp["metadata"];
        assert_eq!(metadata["router_addr"], "192.0.2.1");
        assert_eq!(metadata["peer_bgp_id"], "192.0.2.3");
        assert_eq!(metadata["is_post_policy"], true);
        assert_eq!(metadata["is_adj_rib_out"], true);
        let attrs = &metadata["attrs"];
        assert_eq!(attrs["as_path"], serde_json::json!([64496, 64497]));
        assert_eq!(attrs["next_hop"], "198.51.100.42");
        assert_eq!(attrs["communities"], serde_json::json!([[64496, 23]]));
        assert_eq!(
            attrs["extended_communities"],
            serde_json::json!([[1, 2, [3, 4, 5, 6, 7, 8]]])
        );
        assert_eq!(
            attrs["large_communities"],
            serde_json::json!([[64497, 25, 26]])
        );
        assert_eq!(attrs["local_preference"], 150);
        bmp
    };
    assert_eq!(read()["id"], read()["id"]);
}

#[test]
fn peer_and_router_state_keep_the_typed_event_and_fences() {
    let (outcome, outputs, _) = run("arancini.peers.router.64496", &peer("down"));
    assert_eq!(outcome, TransformOutcome::Stored);
    let Some(Payload::BmpPeerSessionInput(input)) = &outputs.state_inputs[0].payload else {
        panic!("expected peer state")
    };
    let event = input.event.as_ref().unwrap();
    assert_eq!(event.reason_code, Some(0));
    assert_eq!(event.peer_distinguisher, "42");
    assert_eq!(event.local_asn, Some(64501));
    assert_eq!(input.observed_at_ns, observed_ns());
    let heartbeat = BmpRouterEvent {
        router_addr: "192.0.2.1".into(),
        state: "connected".into(),
        event: "heartbeat".into(),
        timestamp_ns: observed_ns(),
        connection_id: event.connection_id.clone(),
    };
    let (outcome, outputs, sinks) = run("arancini.routers.router", &heartbeat.encode_to_vec());
    assert_eq!(outcome, TransformOutcome::Stored);
    let Some(Payload::BmpRouterStateInput(input)) = &outputs.state_inputs[0].payload else {
        panic!("expected router state")
    };
    assert_eq!(input.event.as_ref().unwrap(), &heartbeat);
    assert_eq!(input.stream_sequence, 42);
    assert_eq!(input.state, "heartbeat");
    assert!(sinks.iter().all(|sink| sink.row_count() == 0));
}

#[test]
fn invalid_or_json_messages_do_not_produce_rows_or_state() {
    let valid = route(true);
    let mut trailing = valid.clone();
    trailing.extend_from_slice(&[0; 8]);
    let json = br#"{"router_addr":"192.0.2.1","peer_addr":"198.51.100.2","peer_asn":64496,"state":"up","connection_id":"example"}"#;
    for (subject, bytes) in [
        ("arancini.updates", json.as_slice()),
        ("arancini.peers", json.as_slice()),
        ("arancini.updates.router.64496.ipv4", json.as_slice()),
        ("arancini.peers.router.64496", json.as_slice()),
        ("arancini.routers.router", json.as_slice()),
        ("arancini.routers.router", &[]),
        ("arancini.peers.router.64496", &[]),
        (
            "arancini.updates.router.64496.ipv4",
            &valid[..valid.len() - 1],
        ),
        ("arancini.updates.router.64496.ipv4", &trailing),
    ] {
        let (outcome, outputs, sinks) = run(subject, bytes);
        assert!(
            matches!(outcome, TransformOutcome::DeadLetter { .. }),
            "{subject}"
        );
        assert!(sinks.iter().all(|sink| sink.row_count() == 0));
        assert!(outputs.state_inputs.is_empty());
        assert!(outputs.candidates.is_empty());
    }
}

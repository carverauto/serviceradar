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
    let transform = if subject == "arancini.routers" || subject.starts_with("arancini.routers.") {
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
        assert!(metadata["path_id"].is_null());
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
        for absent in [
            "multi_exit_discriminator",
            "only_to_customer",
            "aggregator_asn",
            "aggregator_bgp_id",
            "originator_id",
            "mp_reach_afi",
            "mp_reach_safi",
            "mp_unreach_afi",
            "mp_unreach_safi",
        ] {
            assert!(attrs[absent].is_null(), "expected {absent} to be null");
        }
        bmp
    };
    assert_eq!(read()["id"], read()["id"]);
}

#[test]
fn route_preserves_zero_vs_absent_attributes_and_zero_header_timestamp() {
    let mut message = capnp::message::Builder::new_default();
    let mut update = message.init_root::<crate::update_capnp::update::Builder>();
    update.set_router_addr(&[192, 0, 2, 1]);
    update.set_peer_addr(&[198, 51, 100, 2]);
    update.set_peer_asn(64496);
    update.set_prefix_addr(&[203, 0, 113, 0]);
    update.set_prefix_len(24);
    update.set_peer_type(1);
    update.set_peer_distinguisher(0x1234_5678_9abc_def0);
    update.set_path_id(0);
    update.set_has_path_id(true);
    update.set_announced(true);
    update.set_time_bmp_header_ns(0);
    update.set_time_received_ns(observed_ns() as u64 + 1_000_000_000);
    update.set_multi_exit_disc(0);
    update.set_has_multi_exit_disc(true);
    update.set_local_preference(0);
    update.set_has_local_preference(true);
    update.set_only_to_customer(0);
    update.set_has_only_to_customer(true);
    update.set_aggregator_asn(0);
    update.set_has_aggregator_asn(true);
    update.set_aggregator_bgp_id(0);
    update.set_has_aggregator_bgp_id(true);
    update.set_originator_id(0);
    update.set_has_originator_id(true);
    update.set_mp_reach_afi(0);
    update.set_has_mp_reach_afi(true);
    update.set_mp_reach_safi(0);
    update.set_has_mp_reach_safi(true);
    update.set_mp_unreach_afi(0);
    update.set_has_mp_unreach_afi(true);
    update.set_mp_unreach_safi(0);
    update.set_has_mp_unreach_safi(true);
    let payload = capnp::serialize::write_message_to_words(&message);

    let (outcome, outputs, sinks) = run("arancini.updates.router.64496.ipv4", &payload);
    assert_eq!(outcome, TransformOutcome::Stored);
    assert!(outputs.state_inputs.is_empty());
    let bmp: Value = serde_json::from_slice(sinks[0].bytes()).unwrap();
    let event: Value = serde_json::from_slice(sinks[1].bytes()).unwrap();

    assert_eq!(bmp["time"], "2026-01-02 03:04:06.123456");
    assert_eq!(event["time"], "2026-01-02 03:04:06.123456");
    for doc in [&bmp["metadata"], &event["metadata"], &event["unmapped"]] {
        assert_eq!(doc["time_bmp_header_ns"], "1970-01-01T00:00:00Z");
        assert_eq!(doc["time_received_ns"], "2026-01-02T03:04:06.123456Z");
        assert_eq!(doc["path_id"], 0);
        assert_eq!(doc["peer_type"], 1);
        assert_eq!(doc["peer_distinguisher"], 0x1234_5678_9abc_def0u64);
        let attrs = &doc["attrs"];
        assert!(attrs["next_hop"].is_null());
        for present_zero in [
            "multi_exit_discriminator",
            "local_preference",
            "only_to_customer",
            "aggregator_asn",
            "aggregator_bgp_id",
            "originator_id",
            "mp_reach_afi",
            "mp_reach_safi",
            "mp_unreach_afi",
            "mp_unreach_safi",
        ] {
            assert_eq!(attrs[present_zero], 0, "{present_zero}");
        }
    }

    let mut zero_both = capnp::message::Builder::new_default();
    let mut u = zero_both.init_root::<crate::update_capnp::update::Builder>();
    u.set_router_addr(&[192, 0, 2, 1]);
    u.set_peer_addr(&[198, 51, 100, 2]);
    u.set_prefix_addr(&[203, 0, 113, 0]);
    u.set_prefix_len(24);
    let zero_payload = capnp::serialize::write_message_to_words(&zero_both);
    let (outcome, _, sinks) = run("arancini.updates.router.64496.ipv4", &zero_payload);
    assert_eq!(outcome, TransformOutcome::Stored);
    let bmp: Value = serde_json::from_slice(sinks[0].bytes()).unwrap();
    assert_eq!(bmp["time"], "2025-06-15 15:06:40.000000");
    assert_eq!(
        bmp["metadata"]["time_bmp_header_ns"],
        "1970-01-01T00:00:00Z"
    );
    assert_eq!(bmp["metadata"]["time_received_ns"], "1970-01-01T00:00:00Z");
    assert!(bmp["metadata"]["path_id"].is_null());

    let mut path_a = capnp::message::Builder::new_default();
    let mut ua = path_a.init_root::<crate::update_capnp::update::Builder>();
    ua.set_router_addr(&[192, 0, 2, 1]);
    ua.set_peer_addr(&[198, 51, 100, 2]);
    ua.set_prefix_addr(&[203, 0, 113, 0]);
    ua.set_prefix_len(24);
    ua.set_path_id(0xf000_0001);
    ua.set_has_path_id(true);
    ua.set_announced(true);
    ua.set_time_bmp_header_ns(observed_ns() as u64);
    let bytes_a = capnp::serialize::write_message_to_words(&path_a);

    let mut path_b = capnp::message::Builder::new_default();
    let mut ub = path_b.init_root::<crate::update_capnp::update::Builder>();
    ub.set_router_addr(&[192, 0, 2, 1]);
    ub.set_peer_addr(&[198, 51, 100, 2]);
    ub.set_prefix_addr(&[203, 0, 113, 0]);
    ub.set_prefix_len(24);
    ub.set_path_id(0xf000_0002);
    ub.set_has_path_id(true);
    ub.set_announced(true);
    ub.set_time_bmp_header_ns(observed_ns() as u64);
    let bytes_b = capnp::serialize::write_message_to_words(&path_b);

    let (out_a, _, sinks_a) = run("arancini.updates.router.64496.ipv4", &bytes_a);
    let (out_b, _, sinks_b) = run("arancini.updates.router.64496.ipv4", &bytes_b);
    assert_eq!(out_a, TransformOutcome::Stored);
    assert_eq!(out_b, TransformOutcome::Stored);
    let row_a: Value = serde_json::from_slice(sinks_a[0].bytes()).unwrap();
    let row_b: Value = serde_json::from_slice(sinks_b[0].bytes()).unwrap();
    assert_eq!(row_a["metadata"]["path_id"], 0xf000_0001u64);
    assert_eq!(row_b["metadata"]["path_id"], 0xf000_0002u64);
    assert_ne!(row_a["id"], row_b["id"]);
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
fn mapped_ipv6_route_is_distinct_from_an_ipv4_prefix() {
    for (len, expected) in [(24, "192.0.2.0/24"), (120, "::ffff:192.0.2.0/120")] {
        let mut msg = capnp::message::Builder::new_default();
        let mut u = msg.init_root::<crate::update_capnp::update::Builder>();
        u.set_router_addr(&[192, 0, 2, 1]);
        u.set_peer_addr(&[192, 0, 2, 2]);
        u.set_prefix_addr(
            &std::net::Ipv4Addr::new(192, 0, 2, 0)
                .to_ipv6_mapped()
                .octets(),
        );
        u.set_prefix_len(len);
        let bytes = capnp::serialize::write_message_to_words(&msg);
        let (outcome, _, sinks) = run("arancini.updates.router.64496.ip", &bytes);
        assert_eq!(outcome, TransformOutcome::Stored);
        let row: Value = serde_json::from_slice(sinks[0].bytes()).unwrap();
        assert_eq!(row["prefix"], expected);
    }
}

#[test]
fn invalid_or_json_messages_do_not_produce_rows_or_state() {
    let valid = route(true);
    let valid_peer = peer("up");
    let valid_router = BmpRouterEvent {
        router_addr: "192.0.2.1".into(),
        state: "connected".into(),
        event: "connected".into(),
        timestamp_ns: observed_ns(),
        connection_id: "link-example".into(),
    }
    .encode_to_vec();
    let mut trailing = valid.clone();
    trailing.extend_from_slice(&[0; 8]);
    let json = br#"{"router_addr":"192.0.2.1","peer_addr":"198.51.100.2","peer_asn":64496,"state":"up","connection_id":"example"}"#;
    for (subject, bytes) in [
        ("arancini.updates", json.as_slice()),
        ("arancini.peers", json.as_slice()),
        ("arancini.routers", json.as_slice()),
        ("arancini.updates", valid.as_slice()),
        ("arancini.updates.", valid.as_slice()),
        ("arancini.peers", valid_peer.as_slice()),
        ("arancini.peers.", valid_peer.as_slice()),
        ("arancini.routers", valid_router.as_slice()),
        ("arancini.routers.", valid_router.as_slice()),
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

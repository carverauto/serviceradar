use super::*;

#[test]
fn retired_json_routes_never_reach_a_sink() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    for subject in ["bmp.events.test", "bmp.events.v1.b024.partition"] {
        let mut sinks = make_sinks();
        let mut outputs = TransformOutputs::default();
        let outcome = transform_analytics_signals(
            &base_msg(subject, br#"{"announced":true}"#),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut outputs,
        )
        .unwrap();
        assert!(
            matches!(outcome, TransformOutcome::DeadLetter { reason, .. } if reason == "unknown_analytics_subject")
        );
        assert!(sinks.iter().all(|sink| sink.bytes().is_empty()));
        assert!(outputs.state_inputs.is_empty());
    }
}

#[test]
fn siem_skips_blank_router_alias_and_out_of_range_asn() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut sinks = make_sinks();
    let payload = br#"{"router_id":"  ","routerId":"router-example","peer_ip":"192.0.2.10","peer_asn":4294967296}"#;
    let outcome = transform_analytics_signals(
        &base_msg("siem.events.test", payload),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(outcome, TransformOutcome::Stored);
    assert!(
        sink_for(&mut sinks, TableId::BmpRoutingEvents)
            .unwrap()
            .bytes()
            .is_empty()
    );
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
    let json = |key: &str| {
        row[key]
            .as_str()
            .map(|s| serde_json::from_str::<Value>(s).unwrap())
            .unwrap_or_else(|| row[key].clone())
    };
    assert_eq!(json("device")["uid"], "router-example");
    assert!(json("src_endpoint").get("asn").is_none());
}

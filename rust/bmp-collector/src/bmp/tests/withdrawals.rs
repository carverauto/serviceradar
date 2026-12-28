use super::*;

#[tokio::test]
async fn memory_store_tracks_peer_routes_and_emits_peer_up_down_and_synthetic_withdraws() {
    let socket = "192.0.2.1:11019".parse().unwrap();
    let state = Some(PeerScopedState::<NormalizedMemoryStore>::new());
    let (tx, mut rx_all) = test_sink(32);

    let mut init = Bytes::from(vec![3, 0, 0, 0, 6, 4]);
    let outcome = process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut init)
        .await
        .unwrap();
    assert_eq!(outcome, BmpMessageOutcome::Initiated);
    let (_, connected) = rx_all.routers.try_recv().unwrap();
    assert_eq!(connected.router_addr, "192.0.2.1");
    assert_eq!(connected.state, "connected");
    assert_eq!(connected.event, "connected");
    assert_eq!(connected.connection_id, "conn-1");

    // Peer Up with 4-octet local ASN capability (AS_TRANS=23456 in 2-byte header).
    let sent_open = bgp_open_bytes(23_456, Some(4_200_000_001), [192, 0, 2, 1]);
    let recv_open = bgp_open_bytes(64_512, None, [192, 0, 2, 2]);
    let mut peer_up = peer_up_frame(
        1,
        0x0000_fc00_0000_0064,
        [192, 0, 2, 2],
        64_512,
        &sent_open,
        &recv_open,
    );
    let outcome = process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut peer_up)
        .await
        .unwrap();
    assert_eq!(outcome, BmpMessageOutcome::Continue);

    let (_, up_event) = rx_all.peers.try_recv().unwrap();
    assert_eq!(up_event.router_addr, "192.0.2.1");
    assert_eq!(up_event.peer_type, "rd");
    assert_eq!(
        up_event.peer_distinguisher,
        0x0000_fc00_0000_0064u64.to_string()
    );
    assert_eq!(up_event.peer_addr, "192.0.2.2");
    assert_eq!(up_event.peer_bgp_id, "192.0.2.2");
    assert_eq!(up_event.peer_asn, 64_512);
    assert_eq!(up_event.local_asn, Some(4_200_000_001));
    assert_eq!(up_event.state, "up");
    assert_eq!(up_event.reason_code, None);
    assert_eq!(up_event.connection_id, "conn-1");

    // Announce one prefix while peer is up so MemoryStore tracks it under the same RD.
    let mut route = route_frame_for_peer(
        1,
        0x0000_fc00_0000_0064,
        [192, 0, 2, 2],
        64_512,
        &[24, 198, 51, 100],
        &[],
        &[],
    );
    process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut route)
        .await
        .unwrap();
    let announced = rx_all.updates.try_recv().unwrap();
    assert!(announced.update.announced);
    assert!(!announced.update.synthetic);
    assert_eq!(announced.path_id, None);

    // Peer Down publishes the peer-down event before synthetic withdraws.
    while rx_all.order.try_recv().is_ok() {}
    let mut peer_down = peer_down_frame(1, 0x0000_fc00_0000_0064, [192, 0, 2, 2], 64_512, 4);
    process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut peer_down)
        .await
        .unwrap();

    assert_eq!(rx_all.order.try_recv().unwrap(), "peer:down");
    assert_eq!(
        rx_all.order.try_recv().unwrap(),
        "update:synthetic_withdraw"
    );
    assert!(rx_all.order.try_recv().is_err());

    let withdraw = rx_all.updates.try_recv().unwrap();
    assert!(!withdraw.update.announced);
    assert!(withdraw.update.synthetic);
    assert_eq!(withdraw.path_id, None);
    assert_eq!(withdraw.update.prefix_len, 24);
    assert_eq!(withdraw.update.time_bmp_header_ns.timestamp(), 1_893_456_010);

    let (_, down_event) = rx_all.peers.try_recv().unwrap();
    assert_eq!(down_event.state, "down");
    assert_eq!(down_event.peer_asn, 64_512);
    assert_eq!(down_event.reason_code, Some(4));
    assert_eq!(
        down_event.reason.as_deref(),
        Some("remote_system_closed_no_data")
    );
    assert_eq!(down_event.connection_id, "conn-1");

    // Termination emits a router disconnected event.
    let mut term = Bytes::from(vec![3, 0, 0, 0, 6, 5]);
    let outcome = process_bmp_message(state, tx, socket, "conn-1", &mut term)
        .await
        .unwrap();
    assert_eq!(outcome, BmpMessageOutcome::Terminated);
    let (_, disconnected) = rx_all.routers.try_recv().unwrap();
    assert_eq!(disconnected.state, "disconnected");
    assert_eq!(disconnected.event, "disconnected");
    assert_eq!(disconnected.connection_id, "conn-1");
}

#[tokio::test]
async fn reannouncements_publish_path_changes_while_preserving_withdraw_filter_and_single_synthetic_withdraw()
 {
    let socket = "192.0.2.1:11019".parse().unwrap();
    let state = Some(PeerScopedState::<NormalizedMemoryStore>::new());
    let (tx, mut rx_all) = test_sink(32);

    let sent_open = bgp_open_bytes(64_500, None, [192, 0, 2, 1]);
    let recv_open = bgp_open_bytes(64_512, None, [192, 0, 2, 2]);
    let mut peer_up = peer_up_frame(0, 0, [192, 0, 2, 2], 64_512, &sent_open, &recv_open);
    process_bmp_message(state.clone(), tx.clone(), socket, "conn-2", &mut peer_up)
        .await
        .unwrap();
    let _ = rx_all.peers.try_recv().unwrap();

    let prefix = [24, 198, 51, 100];
    let mut first = route_frame(&prefix, &[], &as_path_attr(&[64_512]));
    process_bmp_message(state.clone(), tx.clone(), socket, "conn-2", &mut first)
        .await
        .unwrap();

    let mut reannounced = route_frame(&prefix, &[], &as_path_attr(&[64_513, 64_512]));
    process_bmp_message(
        state.clone(),
        tx.clone(),
        socket,
        "conn-2",
        &mut reannounced,
    )
    .await
    .unwrap();

    let first_update = rx_all.updates.try_recv().unwrap();
    assert!(first_update.update.announced);
    assert_eq!(first_update.update.attrs.as_path, vec![64_512]);

    let second_update = rx_all.updates.try_recv().unwrap();
    assert!(second_update.update.announced);
    assert_eq!(second_update.update.attrs.as_path, vec![64_513, 64_512]);
    assert!(rx_all.updates.try_recv().is_err());

    // Withdraw of an untracked prefix stays filtered; withdraw of a tracked prefix is emitted once.
    let other_prefix = [24, 203, 0, 113];
    let mut untracked_withdraw = route_frame(&[], &other_prefix, &[]);
    process_bmp_message(
        state.clone(),
        tx.clone(),
        socket,
        "conn-2",
        &mut untracked_withdraw,
    )
    .await
    .unwrap();
    assert!(rx_all.updates.try_recv().is_err());

    let mut tracked_announce = route_frame(&other_prefix, &[], &as_path_attr(&[64_512]));
    process_bmp_message(
        state.clone(),
        tx.clone(),
        socket,
        "conn-2",
        &mut tracked_announce,
    )
    .await
    .unwrap();
    assert!(rx_all.updates.try_recv().unwrap().update.announced);

    let mut tracked_withdraw = route_frame(&[], &other_prefix, &[]);
    process_bmp_message(
        state.clone(),
        tx.clone(),
        socket,
        "conn-2",
        &mut tracked_withdraw,
    )
    .await
    .unwrap();
    let explicit_withdraw = rx_all.updates.try_recv().unwrap();
    assert!(!explicit_withdraw.update.announced);
    assert!(!explicit_withdraw.update.synthetic);

    let mut duplicate_withdraw = route_frame(&[], &other_prefix, &[]);
    process_bmp_message(
        state.clone(),
        tx.clone(),
        socket,
        "conn-2",
        &mut duplicate_withdraw,
    )
    .await
    .unwrap();
    assert!(rx_all.updates.try_recv().is_err());

    // Peer Down emits peer-down first and a single synthetic withdraw for the re-announced prefix.
    while rx_all.order.try_recv().is_ok() {}
    let mut peer_down = peer_down_frame(0, 0, [192, 0, 2, 2], 64_512, 4);
    process_bmp_message(state, tx, socket, "conn-2", &mut peer_down)
        .await
        .unwrap();

    assert_eq!(rx_all.order.try_recv().unwrap(), "peer:down");
    assert_eq!(
        rx_all.order.try_recv().unwrap(),
        "update:synthetic_withdraw"
    );
    assert!(rx_all.order.try_recv().is_err());

    let synthetic = rx_all.updates.try_recv().unwrap();
    assert!(!synthetic.update.announced);
    assert!(synthetic.update.synthetic);
    assert_eq!(
        synthetic.update.prefix_addr,
        "::ffff:198.51.100.0".parse::<std::net::IpAddr>().unwrap()
    );
    assert_eq!(synthetic.update.prefix_len, 24);
    assert!(rx_all.updates.try_recv().is_err());
}

#[tokio::test]
async fn vrf_peers_sharing_ip_isolate_synthetic_withdraws_by_peer_distinguisher_and_type() {
    let socket = "192.0.2.1:11019".parse().unwrap();
    let state = PeerScopedState::<NormalizedMemoryStore>::new();
    let (tx, mut rx_all) = test_sink(32);

    let shared_peer_ip = [192, 0, 2, 5];
    let rd_a = 0x0000_fc00_0000_0001u64;
    let rd_b = 0x0000_fc00_0000_0002u64;
    let sent_open = bgp_open_bytes(64_500, None, [192, 0, 2, 1]);
    let recv_open = bgp_open_bytes(64_512, None, shared_peer_ip);

    // Bring up three peers sharing the same peer IP: two RD VRFs and one Global instance.
    for (peer_type, rd) in [(1, rd_a), (1, rd_b), (0, 0)] {
        let mut up = peer_up_frame(
            peer_type,
            rd,
            shared_peer_ip,
            64_512,
            &sent_open,
            &recv_open,
        );
        process_bmp_message(Some(state.clone()), tx.clone(), socket, "conn-vrf", &mut up)
            .await
            .unwrap();
        let _ = rx_all.peers.try_recv().unwrap();
    }
    assert_eq!(state.scope_count().await, 3);

    // Announce overlapping and distinct prefixes across the three scopes.
    let shared_prefix = [24, 198, 51, 100];
    let rd_a_only = [24, 203, 0, 113];
    let rd_b_only = [24, 192, 0, 2];
    let global_only = [24, 198, 51, 101];

    for (peer_type, rd, prefix) in [
        (1, rd_a, shared_prefix),
        (1, rd_a, rd_a_only),
        (1, rd_b, shared_prefix),
        (1, rd_b, rd_b_only),
        (0, 0, global_only),
    ] {
        let mut route = route_frame_for_peer(
            peer_type,
            rd,
            shared_peer_ip,
            64_512,
            &prefix,
            &[],
            &as_path_attr(&[64_512]),
        );
        process_bmp_message(
            Some(state.clone()),
            tx.clone(),
            socket,
            "conn-vrf",
            &mut route,
        )
        .await
        .unwrap();
        assert!(rx_all.updates.try_recv().unwrap().update.announced);
    }

    // Peer Down on RD A must withdraw only RD A's prefixes and prune only RD A's scope.
    let mut down_a = peer_down_frame(1, rd_a, shared_peer_ip, 64_512, 4);
    process_bmp_message(
        Some(state.clone()),
        tx.clone(),
        socket,
        "conn-vrf",
        &mut down_a,
    )
    .await
    .unwrap();
    let (_, down_event_a) = rx_all.peers.try_recv().unwrap();
    assert_eq!(down_event_a.peer_distinguisher, rd_a.to_string());

    let mut withdrawn_a = Vec::new();
    while let Ok(r) = rx_all.updates.try_recv() {
        assert!(!r.update.announced);
        assert!(r.update.synthetic);
        withdrawn_a.push(r.update.prefix_addr.to_string());
    }
    withdrawn_a.sort();
    assert_eq!(
        withdrawn_a,
        vec!["::ffff:198.51.100.0", "::ffff:203.0.113.0"]
    );
    assert_eq!(state.scope_count().await, 2);

    // RD B still tracks its overlapping prefix: explicit withdraw must still emit.
    let mut explicit_b =
        route_frame_for_peer(1, rd_b, shared_peer_ip, 64_512, &[], &shared_prefix, &[]);
    process_bmp_message(
        Some(state.clone()),
        tx.clone(),
        socket,
        "conn-vrf",
        &mut explicit_b,
    )
    .await
    .unwrap();
    let explicit_withdraw = rx_all.updates.try_recv().unwrap();
    assert!(!explicit_withdraw.update.announced);
    assert!(!explicit_withdraw.update.synthetic);
    assert_eq!(
        explicit_withdraw.update.prefix_addr.to_string(),
        "::ffff:198.51.100.0"
    );

    // Peer Down on RD B withdraws only RD B's remaining prefix; Global scope stays intact.
    let mut down_b = peer_down_frame(1, rd_b, shared_peer_ip, 64_512, 4);
    process_bmp_message(
        Some(state.clone()),
        tx.clone(),
        socket,
        "conn-vrf",
        &mut down_b,
    )
    .await
    .unwrap();
    let _ = rx_all.peers.try_recv().unwrap();
    let synth_b = rx_all.updates.try_recv().unwrap();
    assert!(!synth_b.update.announced);
    assert!(synth_b.update.synthetic);
    assert_eq!(synth_b.update.prefix_addr.to_string(), "::ffff:192.0.2.0");
    assert!(rx_all.updates.try_recv().is_err());
    assert_eq!(state.scope_count().await, 1);

    // Peer Down on Global withdraws Global's prefix and empties all scopes.
    let mut down_global = peer_down_frame(0, 0, shared_peer_ip, 64_512, 4);
    process_bmp_message(
        Some(state.clone()),
        tx.clone(),
        socket,
        "conn-vrf",
        &mut down_global,
    )
    .await
    .unwrap();
    let _ = rx_all.peers.try_recv().unwrap();
    let synth_global = rx_all.updates.try_recv().unwrap();
    assert!(!synth_global.update.announced);
    assert!(synth_global.update.synthetic);
    assert_eq!(
        synth_global.update.prefix_addr.to_string(),
        "::ffff:198.51.101.0"
    );
    assert!(rx_all.updates.try_recv().is_err());
    assert_eq!(state.scope_count().await, 0);
}

#[tokio::test]
async fn add_path_routes_preserve_distinct_paths_through_explicit_and_synthetic_withdraws() {
    let socket = "192.0.2.1:11019".parse().unwrap();
    let state = PeerScopedState::<NormalizedMemoryStore>::new();
    let (tx, mut rx_all) = test_sink(32);

    let sent_open = bgp_open_bytes(64_500, None, [192, 0, 2, 1]);
    let recv_open = bgp_open_bytes(64_512, None, [192, 0, 2, 2]);
    let mut peer_up = peer_up_frame(0, 0, [192, 0, 2, 2], 64_512, &sent_open, &recv_open);
    process_bmp_message(Some(state.clone()), tx.clone(), socket, "conn-ap", &mut peer_up)
        .await
        .unwrap();
    let _ = rx_all.peers.try_recv().unwrap();

    let v4_prefix = [24, 203, 0, 113];
    let v6_prefix = [32, 0x20, 1, 0xd, 0xb8];
    let with_id = |id: u32, pfx: &[u8]| [id.to_be_bytes().as_slice(), pfx].concat();

    let id_a = 0xf000_0001u32;
    let id_b = 0xf000_0002u32;
    let id_v6_a = 0xf100_0001u32;
    let id_v6_b = 0xf100_0002u32;

    // Announce same IPv4 prefix with no path ID, path ID id_a, and path ID id_b.
    for mut frame in [
        route_frame(&v4_prefix, &[], &as_path_attr(&[64_512])),
        route_frame(&with_id(id_a, &v4_prefix), &[], &as_path_attr(&[64_512])),
        route_frame(
            &with_id(id_b, &v4_prefix),
            &[],
            &as_path_attr(&[64_513, 64_512]),
        ),
        route_frame(
            &[],
            &[],
            &mp_attribute_with_nlri(0x90, 14, &with_id(id_v6_a, &v6_prefix)),
        ),
        route_frame(
            &[],
            &[],
            &mp_attribute_with_nlri(0x90, 14, &with_id(id_v6_b, &v6_prefix)),
        ),
    ] {
        process_bmp_message(Some(state.clone()), tx.clone(), socket, "conn-ap", &mut frame)
            .await
            .unwrap();
    }
    let announced_ids: Vec<Option<u32>> = (0..5)
        .map(|_| {
            let route = rx_all.updates.try_recv().unwrap();
            assert!(route.update.announced);
            route.path_id
        })
        .collect();
    assert_eq!(
        announced_ids,
        vec![
            None,
            Some(id_a),
            Some(id_b),
            Some(id_v6_a),
            Some(id_v6_b)
        ]
    );
    assert!(rx_all.updates.try_recv().is_err());

    // Explicitly withdraw one IPv4 path and one IPv6 path; duplicates must be suppressed.
    for mut frame in [
        route_frame(&[], &with_id(id_a, &v4_prefix), &[]),
        route_frame(&[], &with_id(id_a, &v4_prefix), &[]),
        route_frame(
            &[],
            &[],
            &mp_attribute_with_nlri(0x90, 15, &with_id(id_v6_a, &v6_prefix)),
        ),
        route_frame(
            &[],
            &[],
            &mp_attribute_with_nlri(0x90, 15, &with_id(id_v6_a, &v6_prefix)),
        ),
    ] {
        process_bmp_message(Some(state.clone()), tx.clone(), socket, "conn-ap", &mut frame)
            .await
            .unwrap();
    }
    let withdrawn_ids: Vec<Option<u32>> = (0..2)
        .map(|_| {
            let route = rx_all.updates.try_recv().unwrap();
            assert!(!route.update.announced);
            assert!(!route.update.synthetic);
            route.path_id
        })
        .collect();
    assert_eq!(withdrawn_ids, vec![Some(id_a), Some(id_v6_a)]);
    assert!(rx_all.updates.try_recv().is_err());

    // Peer Down synthesizes withdrawals only for the remaining paths with their path IDs.
    while rx_all.order.try_recv().is_ok() {}
    let mut peer_down = peer_down_frame(0, 0, [192, 0, 2, 2], 64_512, 4);
    process_bmp_message(Some(state.clone()), tx, socket, "conn-ap", &mut peer_down)
        .await
        .unwrap();
    assert_eq!(rx_all.order.try_recv().unwrap(), "peer:down");

    let mut synthetic = Vec::new();
    while let Ok(route) = rx_all.updates.try_recv() {
        assert!(!route.update.announced);
        assert!(route.update.synthetic);
        synthetic.push((route.update.prefix_addr.to_string(), route.path_id));
    }
    assert_eq!(
        synthetic,
        vec![
            ("::ffff:203.0.113.0".to_string(), None),
            ("::ffff:203.0.113.0".to_string(), Some(id_b)),
            ("2001:db8::".to_string(), Some(id_v6_b)),
        ]
    );
    assert_eq!(state.scope_count().await, 0);
}

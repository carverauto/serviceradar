use super::*;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn live_bmp_session_peer_and_router_lifecycle_end_to_end() {
    let dir = TempDir::new("session-lifecycle");
    let (_nats, nats_url, js) = start_nats(dir.path()).await;

    let bmp_port = free_port();
    let metrics_port = free_port();
    // 1-second heartbeat so real wall-clock heartbeats arrive promptly.
    let cfg = write_collector_config(dir.path(), &nats_url, bmp_port, metrics_port, 1);
    let _collector = spawn_collector(dir.path(), &cfg, "main");

    wait_for_stream_reconciled(
        &js,
        "ARANCINI_CAUSAL",
        &[
            "arancini.peers.>",
            "arancini.routers.>",
            "arancini.updates.>",
        ],
    )
    .await;

    // Session 1: Initiation -> Heartbeat -> Peer Up -> Announce -> Re-announce
    // -> Untracked/Explicit/Duplicate Withdraw -> Peer Down -> Termination
    let mut tcp1 = connect_bmp_listener(bmp_port).await;
    tcp1.write_all(&initiation_frame())
        .await
        .expect("send Initiation");

    let recs = wait_until_records(
        &js,
        1,
        Duration::from_secs(5),
        "connected + heartbeat",
        |r| {
            r.iter().any(|m| {
                m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "connected"
            }) && r.iter().any(|m| {
                m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "heartbeat"
            })
        },
    )
    .await;

    let connected = recs
        .iter()
        .find(|m| m.payload["event"] == "connected")
        .expect("connected event");
    let heartbeat = recs
        .iter()
        .find(|m| m.payload["event"] == "heartbeat")
        .expect("heartbeat event");
    let conn_id_1 = connected.payload["connection_id"]
        .as_str()
        .expect("connection_id string")
        .to_string();
    let parsed_conn_id_1 =
        uuid::Uuid::parse_str(&conn_id_1).expect("connection_id is a valid UUID");
    assert_eq!(
        parsed_conn_id_1.get_version(),
        Some(uuid::Version::SortRand)
    );
    assert_eq!(connected.payload["router_addr"], "127.0.0.1");
    assert_eq!(connected.payload["state"], "connected");
    assert_eq!(heartbeat.payload["router_addr"], "127.0.0.1");
    assert_eq!(heartbeat.payload["state"], "connected");
    assert_eq!(heartbeat.payload["connection_id"], conn_id_1);
    println!(
        "EVIDENCE[session1-connected]: seq={} subject={} payload={}",
        connected.seq, connected.subject, connected.payload
    );
    println!(
        "EVIDENCE[session1-heartbeat]: seq={} subject={} payload={}",
        heartbeat.seq, heartbeat.subject, heartbeat.payload
    );

    let after_hb_seq = recs.last().map(|m| m.seq + 1).unwrap_or(1);

    // Send Peer Up (RD peer type=1, distinguisher=0x0000_fc00_0000_0064, peer_ip=192.0.2.2,
    // peer_asn=64512, sent_open with AS_TRANS=23456 + 4-octet local ASN 4200000001).
    let distinguisher = 0x0000_fc00_0000_0064u64;
    let sent_open = v6_add_path_open(23_456, Some(4_200_000_001), [192, 0, 2, 1], 1);
    let recv_open = v6_add_path_open(64_512, None, [192, 0, 2, 2], 2);
    tcp1.write_all(&peer_up_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &sent_open,
        &recv_open,
    ))
    .await
    .expect("send Peer Up");

    // Announce 198.51.100.0/24 with AS path [64512], then re-announce with [64513, 64512].
    let prefix_a = [24, 198, 51, 100];
    let prefix_b = [24, 203, 0, 113];
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &prefix_a,
        &[],
        &as_path_attr(&[64_512]),
    ))
    .await
    .expect("send first announce");
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &prefix_a,
        &[],
        &as_path_attr(&[64_513, 64_512]),
    ))
    .await
    .expect("send re-announce");

    // Untracked withdraw (must be filtered), then announce+withdraw+duplicate-withdraw for prefix_b.
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &[],
        &prefix_b,
        &[],
    ))
    .await
    .expect("send untracked withdraw");
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &prefix_b,
        &[],
        &as_path_attr(&[64_512]),
    ))
    .await
    .expect("send prefix_b announce");
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &[],
        &prefix_b,
        &[],
    ))
    .await
    .expect("send prefix_b explicit withdraw");
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &[],
        &prefix_b,
        &[],
    ))
    .await
    .expect("send prefix_b duplicate withdraw");

    // Announce two high Add-Path IPv6 paths for 2001:db8:1::/48, then withdraw the first.
    let v6_prefix = [48, 0x20, 1, 0xd, 0xb8, 0, 1];
    let v6_path_a = 0xf000_0001u32;
    let v6_path_b = 0xf000_0002u32;
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &[],
        &[],
        &mp_v6_add_path_attr(14, v6_path_a, &v6_prefix),
    ))
    .await
    .expect("send IPv6 Add-Path A announce");
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &[],
        &[],
        &mp_v6_add_path_attr(14, v6_path_b, &v6_prefix),
    ))
    .await
    .expect("send IPv6 Add-Path B announce");
    tcp1.write_all(&route_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        &[],
        &[],
        &mp_v6_add_path_attr(15, v6_path_a, &v6_prefix),
    ))
    .await
    .expect("send IPv6 Add-Path A explicit withdraw");

    // Send Peer Down (reason 4 = remote_system_closed_no_data).
    tcp1.write_all(&peer_down_frame(
        1,
        distinguisher,
        [192, 0, 2, 2],
        64_512,
        4,
    ))
    .await
    .expect("send Peer Down");

    // Send Termination and close TCP cleanly.
    tcp1.write_all(&termination_frame())
        .await
        .expect("send Termination");
    tcp1.shutdown().await.expect("shutdown tcp1");
    drop(tcp1);

    let _ = wait_until_records(
        &js,
        after_hb_seq,
        Duration::from_secs(5),
        "peer up, updates, peer down, synthetic withdraw, and router disconnected",
        |r| {
            r.iter().any(|m| {
                m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "disconnected"
            })
        },
    )
    .await;

    // Wait >1.3s to verify no duplicate disconnected event and no further heartbeats after Termination.
    tokio::time::sleep(Duration::from_millis(1300)).await;
    let phase_recs_settled = read_records_since(&js, after_hb_seq).await;

    let peer_events: Vec<&StreamRecord> = phase_recs_settled
        .iter()
        .filter(|m| m.subject == "arancini.peers.v4_127_0_0_1.64512")
        .collect();
    assert_eq!(
        peer_events.len(),
        2,
        "expected Peer Up + Peer Down: {peer_events:#?}"
    );

    let peer_up = peer_events[0];
    assert_eq!(peer_up.payload["router_addr"], "127.0.0.1");
    assert_eq!(peer_up.payload["peer_type"], "rd");
    assert_eq!(
        peer_up.payload["peer_distinguisher"],
        distinguisher.to_string()
    );
    assert_eq!(peer_up.payload["peer_addr"], "192.0.2.2");
    assert_eq!(peer_up.payload["peer_bgp_id"], "192.0.2.2");
    assert_eq!(peer_up.payload["peer_asn"], 64_512);
    assert_eq!(peer_up.payload["local_asn"], 4_200_000_001u64);
    assert_eq!(peer_up.payload["state"], "up");
    assert!(peer_up.payload.get("reason").is_none());
    assert!(peer_up.payload.get("reason_code").is_none());
    assert_eq!(peer_up.payload["connection_id"], conn_id_1);

    let peer_down = peer_events[1];
    assert_eq!(peer_down.payload["router_addr"], "127.0.0.1");
    assert_eq!(peer_down.payload["peer_type"], "rd");
    assert_eq!(peer_down.payload["peer_addr"], "192.0.2.2");
    assert_eq!(peer_down.payload["peer_asn"], 64_512);
    assert_eq!(peer_down.payload["state"], "down");
    assert_eq!(peer_down.payload["reason_code"], 4);
    assert_eq!(peer_down.payload["reason"], "remote_system_closed_no_data");
    assert_eq!(peer_down.payload["connection_id"], conn_id_1);

    let update_events: Vec<&StreamRecord> = phase_recs_settled
        .iter()
        .filter(|m| {
            m.subject
                .starts_with("arancini.updates.v4_127_0_0_1.64512.")
        })
        .collect();
    // Expected 9 updates:
    //   0: announce 198.51.100.0/24 as_path=[64512] (path_id=null)
    //   1: re-announce 198.51.100.0/24 as_path=[64513, 64512]
    //   (untracked withdraw 203.0.113.0/24 suppressed)
    //   2: announce 203.0.113.0/24 as_path=[64512]
    //   3: explicit withdraw 203.0.113.0/24
    //   (duplicate withdraw 203.0.113.0/24 suppressed)
    //   4: announce 2001:db8:1::/48 path_id=v6_path_a
    //   5: announce 2001:db8:1::/48 path_id=v6_path_b
    //   6: explicit withdraw 2001:db8:1::/48 path_id=v6_path_a
    //   7: synthetic withdraw 198.51.100.0/24 path_id=null on Peer Down
    //   8: synthetic withdraw 2001:db8:1::/48 path_id=v6_path_b on Peer Down
    assert_eq!(
        update_events.len(),
        9,
        "expected exactly 9 updates (re-announce kept, untracked/duplicate withdraws suppressed, Add-Path distinct, 2 synthetic withdraws): {update_events:#?}"
    );
    for route in &update_events {
        assert_eq!(route.payload["peer_type"], 1);
        assert_eq!(route.payload["peer_distinguisher"], distinguisher);
    }
    assert_eq!(update_events[0].payload["prefix_addr"], "198.51.100.0");
    assert_eq!(update_events[0].payload["announced"], true);
    assert_eq!(update_events[0].payload["synthetic"], false);
    assert!(update_events[0].payload["path_id"].is_null());
    assert_eq!(
        update_events[0].payload["attrs"]["as_path"],
        serde_json::json!([64512])
    );

    assert_eq!(update_events[1].payload["prefix_addr"], "198.51.100.0");
    assert_eq!(update_events[1].payload["announced"], true);
    assert_eq!(update_events[1].payload["synthetic"], false);
    assert_eq!(
        update_events[1].payload["attrs"]["as_path"],
        serde_json::json!([64513, 64512])
    );

    assert_eq!(update_events[2].payload["prefix_addr"], "203.0.113.0");
    assert_eq!(update_events[2].payload["announced"], true);
    assert_eq!(update_events[2].payload["synthetic"], false);

    assert_eq!(update_events[3].payload["prefix_addr"], "203.0.113.0");
    assert_eq!(update_events[3].payload["announced"], false);
    assert_eq!(update_events[3].payload["synthetic"], false);

    assert_eq!(update_events[4].payload["prefix_addr"], "2001:db8:1::");
    assert_eq!(update_events[4].payload["prefix_len"], 48);
    assert_eq!(update_events[4].payload["announced"], true);
    assert_eq!(update_events[4].payload["path_id"], u64::from(v6_path_a));

    assert_eq!(update_events[5].payload["prefix_addr"], "2001:db8:1::");
    assert_eq!(update_events[5].payload["prefix_len"], 48);
    assert_eq!(update_events[5].payload["announced"], true);
    assert_eq!(update_events[5].payload["path_id"], u64::from(v6_path_b));

    assert_eq!(update_events[6].payload["prefix_addr"], "2001:db8:1::");
    assert_eq!(update_events[6].payload["prefix_len"], 48);
    assert_eq!(update_events[6].payload["announced"], false);
    assert_eq!(update_events[6].payload["synthetic"], false);
    assert_eq!(update_events[6].payload["path_id"], u64::from(v6_path_a));

    // Routes on different families may be withdrawn in either order.
    let mut withdrawn = [update_events[7], update_events[8]];
    withdrawn.sort_by_key(|route| route.payload["path_id"].is_number());
    let [synth_withdraw, synth_withdraw_v6] = withdrawn;
    assert_eq!(synth_withdraw.payload["prefix_addr"], "198.51.100.0");
    assert_eq!(synth_withdraw.payload["prefix_len"], 24);
    assert_eq!(synth_withdraw.payload["announced"], false);
    assert_eq!(synth_withdraw.payload["synthetic"], true);
    assert!(synth_withdraw.payload["path_id"].is_null());

    assert_eq!(synth_withdraw_v6.payload["prefix_addr"], "2001:db8:1::");
    assert_eq!(synth_withdraw_v6.payload["prefix_len"], 48);
    assert_eq!(synth_withdraw_v6.payload["announced"], false);
    assert_eq!(synth_withdraw_v6.payload["synthetic"], true);
    assert_eq!(synth_withdraw_v6.payload["path_id"], u64::from(v6_path_b));

    // Crucial ordering regression: Peer Down MUST land in JetStream BEFORE synthetic withdraws.
    assert!(
        peer_down.seq < synth_withdraw.seq && peer_down.seq < synth_withdraw_v6.seq,
        "Peer Down (seq={}) must precede synthetic withdraws (seq={}, {})",
        peer_down.seq,
        synth_withdraw.seq,
        synth_withdraw_v6.seq
    );

    // Verify exactly ONE disconnected event on Termination + EOF, and no heartbeats after disconnected.
    let disconnected_events: Vec<&StreamRecord> = phase_recs_settled
        .iter()
        .filter(|m| {
            m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "disconnected"
        })
        .collect();
    assert_eq!(
        disconnected_events.len(),
        1,
        "expected exactly one disconnected event on Termination + EOF: {disconnected_events:#?}"
    );
    assert_eq!(disconnected_events[0].payload["connection_id"], conn_id_1);
    let disconnected_seq = disconnected_events[0].seq;
    let late_heartbeats: Vec<&StreamRecord> = phase_recs_settled
        .iter()
        .filter(|m| m.seq > disconnected_seq && m.payload["event"] == "heartbeat")
        .collect();
    assert!(
        late_heartbeats.is_empty(),
        "heartbeat emitted after Termination: {late_heartbeats:#?}"
    );

    println!(
        "EVIDENCE[session1-peer-up]: seq={} subject={} payload={}",
        peer_up.seq, peer_up.subject, peer_up.payload
    );
    println!(
        "EVIDENCE[session1-reannounce]: seq1={} as_path1={} seq2={} as_path2={}",
        update_events[0].seq,
        update_events[0].payload["attrs"]["as_path"],
        update_events[1].seq,
        update_events[1].payload["attrs"]["as_path"]
    );
    println!(
        "EVIDENCE[session1-peer-down-before-synthetic]: peer_down_seq={} synthetic_withdraw_seq={} peer_down={} synthetic_withdraw={}",
        peer_down.seq, synth_withdraw.seq, peer_down.payload, synth_withdraw.payload
    );
    println!(
        "EVIDENCE[session1-terminated]: seq={} subject={} payload={}",
        disconnected_events[0].seq, disconnected_events[0].subject, disconnected_events[0].payload
    );

    // Session 2: Abrupt TCP connection loss emits disconnected with a NEW connection_id
    let next_seq = phase_recs_settled.last().map(|m| m.seq + 1).unwrap_or(1);
    let mut tcp2 = connect_bmp_listener(bmp_port).await;
    tcp2.write_all(&initiation_frame())
        .await
        .expect("send session 2 Initiation");

    let s2_conn_recs = wait_until_records(
        &js,
        next_seq,
        Duration::from_secs(5),
        "session 2 connected",
        |r| {
            r.iter().any(|m| {
                m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "connected"
            })
        },
    )
    .await;
    let s2_connected = s2_conn_recs
        .iter()
        .find(|m| m.payload["event"] == "connected")
        .expect("session 2 connected");
    let conn_id_2 = s2_connected.payload["connection_id"]
        .as_str()
        .expect("session 2 connection_id")
        .to_string();
    let parsed_conn_id_2 =
        uuid::Uuid::parse_str(&conn_id_2).expect("session 2 connection_id is a valid UUID");
    assert_eq!(
        parsed_conn_id_2.get_version(),
        Some(uuid::Version::SortRand)
    );
    assert_ne!(
        conn_id_1, conn_id_2,
        "reconnect must generate a distinct connection_id"
    );

    // Drop TCP without sending BMP Termination.
    drop(tcp2);
    let s2_all = wait_until_records(
        &js,
        next_seq,
        Duration::from_secs(5),
        "session 2 disconnected on TCP loss",
        |r| {
            r.iter().any(|m| {
                m.subject == "arancini.routers.v4_127_0_0_1"
                    && m.payload["event"] == "disconnected"
                    && m.payload["connection_id"] == conn_id_2
            })
        },
    )
    .await;
    let s2_disconnected = s2_all
        .iter()
        .find(|m| m.payload["event"] == "disconnected")
        .expect("session 2 disconnected");
    println!(
        "EVIDENCE[session2-abrupt-loss]: connected_seq={} disconnected_seq={} conn_id_1={} conn_id_2={}",
        s2_connected.seq, s2_disconnected.seq, conn_id_1, conn_id_2
    );

    // Adversarial boundary: Non-Initiation first frame rejected with zero events
    let next_seq = s2_all.last().map(|m| m.seq + 1).unwrap_or(1);
    let mut bad_tcp = connect_bmp_listener(bmp_port).await;
    bad_tcp
        .write_all(&route_frame(
            0,
            0,
            [192, 0, 2, 2],
            64_512,
            &prefix_a,
            &[],
            &as_path_attr(&[64_512]),
        ))
        .await
        .expect("send non-initiation first frame");
    // Collector must close the TCP connection.
    let mut buf = [0u8; 16];
    let n = tokio::time::timeout(Duration::from_secs(3), bad_tcp.read(&mut buf))
        .await
        .expect("collector should close non-initiation session promptly")
        .expect("read EOF");
    assert_eq!(
        n, 0,
        "expected clean EOF from rejected non-initiation session"
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    let bad_recs = read_records_since(&js, next_seq).await;
    assert!(
        bad_recs.is_empty(),
        "rejected non-initiation connection must emit zero JetStream events, got: {bad_recs:#?}"
    );
    println!("EVIDENCE[non-initiation-rejected]: eof_bytes={n} jetstream_events_emitted=0");
}

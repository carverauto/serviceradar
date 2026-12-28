use super::*;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn live_vrf_peers_sharing_ip_isolate_state_and_synthetic_withdraws_by_rd_and_peer_type() {
    let dir = TempDir::new("vrf-isolation");
    let (_nats, nats_url, js) = start_nats(dir.path()).await;

    let bmp_port = free_port();
    let metrics_port = free_port();
    let cfg = write_collector_config(dir.path(), &nats_url, bmp_port, metrics_port, 30);
    let _collector = spawn_collector(dir.path(), &cfg, "vrf");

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

    let mut tcp = connect_bmp_listener(bmp_port).await;
    tcp.write_all(&initiation_frame())
        .await
        .expect("send Initiation");

    let init_recs = wait_until_records(&js, 1, Duration::from_secs(5), "router connected", |r| {
        r.iter().any(|m| {
            m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "connected"
        })
    })
    .await;
    let phase1_start = init_recs.last().map(|m| m.seq + 1).unwrap_or(1);

    let shared_peer_ip = [192, 0, 2, 5];
    let second_peer_ip = [192, 0, 2, 6];
    let rd_a = 0x0000_fc00_0000_0001u64;
    let rd_b = 0x0000_fc00_0000_0002u64;
    let rd_unknown = 0x0000_fc00_0000_0003u64;
    let rd_a_str = rd_a.to_string();
    let rd_b_str = rd_b.to_string();
    let rd_unknown_str = rd_unknown.to_string();

    let sent_open = bgp_open_bytes(64_500, None, [192, 0, 2, 1]);
    let recv_open_shared = bgp_open_bytes(64_512, None, shared_peer_ip);
    let recv_open_second = bgp_open_bytes(64_512, None, second_peer_ip);

    // Bring up four scopes sharing peer IP 192.0.2.5 (RD A, RD B, Global, Local)
    // plus a second peer 192.0.2.6 in RD A to verify multi-peer retention inside one VRF scope.
    for (peer_type, rd, peer_ip, recv_open) in [
        (1u8, rd_a, shared_peer_ip, &recv_open_shared),
        (1u8, rd_a, second_peer_ip, &recv_open_second),
        (1u8, rd_b, shared_peer_ip, &recv_open_shared),
        (0u8, 0u64, shared_peer_ip, &recv_open_shared),
        (2u8, 0u64, shared_peer_ip, &recv_open_shared),
    ] {
        tcp.write_all(&peer_up_frame(
            peer_type, rd, peer_ip, 64_512, &sent_open, recv_open,
        ))
        .await
        .expect("send Peer Up");
    }

    // All prefixes strictly in RFC 5737 documentation space.
    let shared_prefix = [25, 198, 51, 100, 0]; // 198.51.100.0/25 (announced by both RD A and RD B)
    let rd_a_only = [25, 203, 0, 113, 0]; // 203.0.113.0/25
    let rd_a_peer2_only = [25, 198, 51, 100, 128]; // 198.51.100.128/25
    let rd_b_only = [25, 192, 0, 2, 0]; // 192.0.2.0/25
    let global_only = [25, 192, 0, 2, 128]; // 192.0.2.128/25
    let local_only = [25, 203, 0, 113, 128]; // 203.0.113.128/25
    let rd_a_reentry = [26, 203, 0, 113, 64]; // 203.0.113.64/26

    for (peer_type, rd, peer_ip, prefix) in [
        (1u8, rd_a, shared_peer_ip, shared_prefix),
        (1u8, rd_a, shared_peer_ip, rd_a_only),
        (1u8, rd_a, second_peer_ip, rd_a_peer2_only),
        (1u8, rd_b, shared_peer_ip, shared_prefix),
        (1u8, rd_b, shared_peer_ip, rd_b_only),
        (0u8, 0u64, shared_peer_ip, global_only),
        (2u8, 0u64, shared_peer_ip, local_only),
    ] {
        tcp.write_all(&route_frame(
            peer_type,
            rd,
            peer_ip,
            64_512,
            &prefix,
            &[],
            &as_path_attr(&[64_512]),
        ))
        .await
        .expect("send route announce");
    }

    // Wait for all 5 Peer Ups and 7 announcements before triggering Peer Down on RD A (192.0.2.5).
    let setup_recs = wait_until_records(
        &js,
        phase1_start,
        Duration::from_secs(5),
        "initial 5 Peer Ups and 7 announcements",
        |r| {
            let ups = r
                .iter()
                .filter(|m| {
                    m.subject == "arancini.peers.v4_127_0_0_1.64512" && m.payload["state"] == "up"
                })
                .count();
            let anns = r
                .iter()
                .filter(|m| {
                    m.subject
                        .starts_with("arancini.updates.v4_127_0_0_1.64512.")
                        && m.payload["announced"] == true
                })
                .count();
            ups == 5 && anns == 7
        },
    )
    .await;

    // -------------------------------------------------------------------------
    // Phase 1: Peer Down on RD A for 192.0.2.5 withdraws ONLY RD A's prefixes
    // for 192.0.2.5, preserving RD B, Global, Local, and peer 192.0.2.6 in RD A.
    // -------------------------------------------------------------------------
    let down_a_start = setup_recs.last().map(|m| m.seq + 1).unwrap_or(1);
    tcp.write_all(&peer_down_frame(1, rd_a, shared_peer_ip, 64_512, 4))
        .await
        .expect("send Peer Down for RD A 192.0.2.5");

    // Adversarial cross-VRF explicit withdraw: RD A withdraws RD B's exclusive prefix.
    // Must be suppressed and must not affect RD B's tracked state.
    tcp.write_all(&route_frame(
        1,
        rd_a,
        shared_peer_ip,
        64_512,
        &[],
        &rd_b_only,
        &[],
    ))
    .await
    .expect("send cross-VRF explicit withdraw on RD A");

    // Adversarial unknown-scope Peer Down: untracked RD C sharing 192.0.2.5.
    // Emits Peer Down event (acting as a sequential FIFO barrier for the prior frames)
    // with ZERO synthetic withdraws and no effect on any existing scope.
    tcp.write_all(&peer_down_frame(1, rd_unknown, shared_peer_ip, 64_512, 4))
        .await
        .expect("send Peer Down for untracked RD C");

    let down_a_recs = wait_until_records(
        &js,
        down_a_start,
        Duration::from_secs(5),
        "RD A Peer Down + synthetic withdraws + RD C Peer Down barrier",
        |r| {
            r.iter().any(|m| {
                m.subject == "arancini.peers.v4_127_0_0_1.64512"
                    && m.payload["state"] == "down"
                    && m.payload["peer_distinguisher"] == rd_unknown_str
            })
        },
    )
    .await;

    let down_a_peer = down_a_recs
        .iter()
        .find(|m| {
            m.subject == "arancini.peers.v4_127_0_0_1.64512"
                && m.payload["state"] == "down"
                && m.payload["peer_distinguisher"] == rd_a_str
        })
        .expect("RD A Peer Down event");
    let down_unknown_peer = down_a_recs
        .iter()
        .find(|m| {
            m.subject == "arancini.peers.v4_127_0_0_1.64512"
                && m.payload["state"] == "down"
                && m.payload["peer_distinguisher"] == rd_unknown_str
        })
        .expect("RD C Peer Down event");
    assert_eq!(down_a_peer.payload["peer_type"], "rd");
    assert_eq!(down_a_peer.payload["peer_addr"], "192.0.2.5");

    let down_a_updates: Vec<&StreamRecord> = down_a_recs
        .iter()
        .filter(|m| m.subject.starts_with("arancini.updates."))
        .collect();
    let mut withdrawn_a_prefixes: Vec<String> = down_a_updates
        .iter()
        .map(|m| {
            assert_eq!(m.payload["peer_addr"], "192.0.2.5");
            assert_eq!(m.payload["announced"], false);
            assert_eq!(m.payload["synthetic"], true);
            assert!(
                down_a_peer.seq < m.seq && m.seq < down_unknown_peer.seq,
                "RD A synthetic withdraw (seq={}) must fall between RD A Peer Down (seq={}) and RD C Peer Down (seq={})",
                m.seq,
                down_a_peer.seq,
                down_unknown_peer.seq
            );
            format!(
                "{}/{}",
                m.payload["prefix_addr"].as_str().unwrap(),
                m.payload["prefix_len"].as_u64().unwrap()
            )
        })
        .collect();
    withdrawn_a_prefixes.sort();
    assert_eq!(
        withdrawn_a_prefixes,
        vec!["198.51.100.0/25", "203.0.113.0/25"],
        "RD A Peer Down leaked prefixes from another VRF/peer or missed RD A prefixes: {down_a_updates:#?}"
    );
    println!(
        "EVIDENCE[vrf-rd-a-down]: peer_down_seq={} unknown_rd_down_seq={} synthetic_withdraws={:?}",
        down_a_peer.seq, down_unknown_peer.seq, withdrawn_a_prefixes
    );

    // -------------------------------------------------------------------------
    // Phase 2: Explicit withdraw on RD B for overlapping prefix 198.51.100.0/25
    // still emits; duplicate explicit withdraw is suppressed; Peer Down on RD B
    // withdraws ONLY RD B's remaining prefix 192.0.2.0/25.
    // -------------------------------------------------------------------------
    let phase2_start = down_a_recs.last().map(|m| m.seq + 1).unwrap_or(1);
    tcp.write_all(&route_frame(
        1,
        rd_b,
        shared_peer_ip,
        64_512,
        &[],
        &shared_prefix,
        &[],
    ))
    .await
    .expect("send RD B explicit withdraw of overlapping prefix");
    tcp.write_all(&route_frame(
        1,
        rd_b,
        shared_peer_ip,
        64_512,
        &[],
        &shared_prefix,
        &[],
    ))
    .await
    .expect("send RD B duplicate explicit withdraw");
    tcp.write_all(&peer_down_frame(1, rd_b, shared_peer_ip, 64_512, 4))
        .await
        .expect("send Peer Down for RD B");

    // Local (peer_type=2, rd=0) Peer Down acts as sequential barrier AND tests
    // peer_type isolation when peer_distinguisher == 0 (Global stays untouched).
    tcp.write_all(&peer_down_frame(2, 0, shared_peer_ip, 64_512, 4))
        .await
        .expect("send Peer Down for Local peer_type=2 rd=0");

    // Global (peer_type=0, rd=0) Peer Down withdraws ONLY Global's 192.0.2.128/25.
    tcp.write_all(&peer_down_frame(0, 0, shared_peer_ip, 64_512, 4))
        .await
        .expect("send Peer Down for Global peer_type=0 rd=0");

    // Peer Down for 192.0.2.6 in RD A verifies RD A scope was NOT pruned when
    // 192.0.2.5 went down, so 192.0.2.6 still emits synthetic withdraw 198.51.100.128/25.
    tcp.write_all(&peer_down_frame(1, rd_a, second_peer_ip, 64_512, 4))
        .await
        .expect("send Peer Down for RD A second peer 192.0.2.6");

    // Now RD A is completely empty (pruned). Re-enter RD A with 192.0.2.5,
    // announce a fresh prefix 203.0.113.64/26, and Peer Down again to verify
    // clean re-creation after pruning with zero stale prefixes.
    tcp.write_all(&peer_up_frame(
        1,
        rd_a,
        shared_peer_ip,
        64_512,
        &sent_open,
        &recv_open_shared,
    ))
    .await
    .expect("send RD A re-entry Peer Up");
    tcp.write_all(&route_frame(
        1,
        rd_a,
        shared_peer_ip,
        64_512,
        &rd_a_reentry,
        &[],
        &as_path_attr(&[64_512]),
    ))
    .await
    .expect("send RD A re-entry announce");
    tcp.write_all(&peer_down_frame(1, rd_a, shared_peer_ip, 64_512, 4))
        .await
        .expect("send RD A re-entry Peer Down");

    // Terminate cleanly as final barrier so every preceding frame has settled in JetStream.
    tcp.write_all(&termination_frame())
        .await
        .expect("send Termination");
    tcp.shutdown().await.expect("shutdown tcp");
    drop(tcp);

    let phase2_recs = wait_until_records(
        &js,
        phase2_start,
        Duration::from_secs(5),
        "RD B/Local/Global/peer2/re-entry lifecycle and router disconnected",
        |r| {
            r.iter().any(|m| {
                m.subject == "arancini.routers.v4_127_0_0_1" && m.payload["event"] == "disconnected"
            })
        },
    )
    .await;

    let p2_updates: Vec<&StreamRecord> = phase2_recs
        .iter()
        .filter(|m| m.subject.starts_with("arancini.updates."))
        .collect();
    // Expected exact ordered update sequence in Phase 2:
    //   0: explicit withdraw on RD B (192.0.2.5) for 198.51.100.0/25 (duplicate suppressed)
    //   1: synthetic withdraw on RD B Peer Down (192.0.2.5) for 192.0.2.0/25
    //   2: synthetic withdraw on Local (peer_type=2, rd=0) Peer Down (192.0.2.5) for 203.0.113.128/25
    //   3: synthetic withdraw on Global (peer_type=0, rd=0) Peer Down (192.0.2.5) for 192.0.2.128/25
    //   4: synthetic withdraw on RD A Peer Down (192.0.2.6) for 198.51.100.128/25
    //   5: announce on RD A re-entry (192.0.2.5) for 203.0.113.64/26
    //   6: synthetic withdraw on RD A re-entry Peer Down (192.0.2.5) for 203.0.113.64/26
    assert_eq!(
        p2_updates.len(),
        7,
        "expected exactly 7 updates across RD B, Local, Global, RD A peer2, and RD A re-entry: {p2_updates:#?}"
    );

    let expected = [
        ("192.0.2.5", "198.51.100.0", 25u64, false, false),
        ("192.0.2.5", "192.0.2.0", 25, false, true),
        ("192.0.2.5", "203.0.113.128", 25, false, true),
        ("192.0.2.5", "192.0.2.128", 25, false, true),
        ("192.0.2.6", "198.51.100.128", 25, false, true),
        ("192.0.2.5", "203.0.113.64", 26, true, false),
        ("192.0.2.5", "203.0.113.64", 26, false, true),
    ];
    for (idx, (peer, prefix, len, announced, synthetic)) in expected.iter().enumerate() {
        let u = p2_updates[idx];
        assert_eq!(u.payload["peer_addr"], *peer, "update[{idx}] peer_addr");
        assert_eq!(
            u.payload["prefix_addr"], *prefix,
            "update[{idx}] prefix_addr"
        );
        assert_eq!(u.payload["prefix_len"], *len, "update[{idx}] prefix_len");
        assert_eq!(
            u.payload["announced"], *announced,
            "update[{idx}] announced"
        );
        assert_eq!(
            u.payload["synthetic"], *synthetic,
            "update[{idx}] synthetic"
        );
    }

    // Verify Peer Down precedes synthetic withdraw for RD B, Local, Global, RD A peer2, and RD A re-entry.
    let p2_peer_downs: Vec<&StreamRecord> = phase2_recs
        .iter()
        .filter(|m| {
            m.subject == "arancini.peers.v4_127_0_0_1.64512" && m.payload["state"] == "down"
        })
        .collect();
    assert_eq!(
        p2_peer_downs.len(),
        5,
        "expected 5 Peer Down events in Phase 2 (RD B, Local, Global, RD A peer2, RD A re-entry): {p2_peer_downs:#?}"
    );
    assert_eq!(p2_peer_downs[0].payload["peer_type"], "rd");
    assert_eq!(p2_peer_downs[0].payload["peer_distinguisher"], rd_b_str);
    assert!(p2_peer_downs[0].seq < p2_updates[1].seq);

    assert_eq!(p2_peer_downs[1].payload["peer_type"], "local");
    assert_eq!(p2_peer_downs[1].payload["peer_distinguisher"], "0");
    assert!(p2_peer_downs[1].seq < p2_updates[2].seq);

    assert_eq!(p2_peer_downs[2].payload["peer_type"], "global");
    assert_eq!(p2_peer_downs[2].payload["peer_distinguisher"], "0");
    assert!(p2_peer_downs[2].seq < p2_updates[3].seq);

    assert_eq!(p2_peer_downs[3].payload["peer_type"], "rd");
    assert_eq!(p2_peer_downs[3].payload["peer_distinguisher"], rd_a_str);
    assert_eq!(p2_peer_downs[3].payload["peer_addr"], "192.0.2.6");
    assert!(p2_peer_downs[3].seq < p2_updates[4].seq);

    assert_eq!(p2_peer_downs[4].payload["peer_type"], "rd");
    assert_eq!(p2_peer_downs[4].payload["peer_distinguisher"], rd_a_str);
    assert_eq!(p2_peer_downs[4].payload["peer_addr"], "192.0.2.5");
    assert!(p2_peer_downs[4].seq < p2_updates[6].seq);

    println!(
        "EVIDENCE[vrf-rd-b-explicit-and-down]: explicit_seq={} peer_down_seq={} synth_seq={} synth_prefix={}/{}",
        p2_updates[0].seq,
        p2_peer_downs[0].seq,
        p2_updates[1].seq,
        p2_updates[1].payload["prefix_addr"],
        p2_updates[1].payload["prefix_len"]
    );
    println!(
        "EVIDENCE[vrf-peer-type-rd0-isolation]: local_down_seq={} local_synth={}/{} global_down_seq={} global_synth={}/{}",
        p2_peer_downs[1].seq,
        p2_updates[2].payload["prefix_addr"],
        p2_updates[2].payload["prefix_len"],
        p2_peer_downs[2].seq,
        p2_updates[3].payload["prefix_addr"],
        p2_updates[3].payload["prefix_len"]
    );
    println!(
        "EVIDENCE[vrf-same-rd-multi-peer-and-reentry]: peer2_down_seq={} peer2_synth={}/{} reentry_announce_seq={} reentry_down_seq={} reentry_synth={}/{}",
        p2_peer_downs[3].seq,
        p2_updates[4].payload["prefix_addr"],
        p2_updates[4].payload["prefix_len"],
        p2_updates[5].seq,
        p2_peer_downs[4].seq,
        p2_updates[6].payload["prefix_addr"],
        p2_updates[6].payload["prefix_len"]
    );
}

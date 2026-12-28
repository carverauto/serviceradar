use super::*;

// Invented frames assembled from BMP/BGP field layouts, never a capture.
fn route_frame_for_peer(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    announced: &[u8],
    withdrawn: &[u8],
    attributes: &[u8],
) -> Bytes {
    let mut bgp = vec![255; 16];
    bgp.extend_from_slice(
        &((23 + announced.len() + withdrawn.len() + attributes.len()) as u16).to_be_bytes(),
    );
    bgp.push(2);
    bgp.extend_from_slice(&(withdrawn.len() as u16).to_be_bytes());
    bgp.extend_from_slice(withdrawn);
    bgp.extend_from_slice(&(attributes.len() as u16).to_be_bytes());
    bgp.extend_from_slice(attributes);
    bgp.extend_from_slice(announced);
    let peer = per_peer_header_bytes(
        peer_type,
        distinguisher,
        peer_ip,
        peer_asn,
        peer_ip,
        1_893_456_000,
    );
    let mut frame = vec![3];
    frame.extend_from_slice(&((6 + peer.len() + bgp.len()) as u32).to_be_bytes());
    frame.push(0);
    frame.extend_from_slice(&peer);
    frame.extend_from_slice(&bgp);
    Bytes::from(frame)
}

fn route_frame(announced: &[u8], withdrawn: &[u8], attributes: &[u8]) -> Bytes {
    route_frame_for_peer(
        0,
        0,
        [192, 0, 2, 2],
        64512,
        announced,
        withdrawn,
        attributes,
    )
}

fn mp_attribute_with_nlri(flags: u8, kind: u8, nlri: &[u8]) -> Vec<u8> {
    let mut body = vec![0, 2, 1]; // IPv6 unicast.
    if kind == 14 {
        body.push(16);
        body.extend_from_slice(&[0x20, 1, 0xd, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
        body.push(0);
    }
    body.extend_from_slice(nlri);
    let mut attribute = vec![flags, kind];
    attribute.extend_from_slice(&(body.len() as u16).to_be_bytes());
    attribute.extend_from_slice(&body);
    attribute
}

fn mp_attribute(kind: u8, count: usize) -> Vec<u8> {
    mp_attribute_with_nlri(0x90, kind, &[32, 0x20, 1, 0xd, 0xb8].repeat(count))
}

#[derive(Clone)]
struct TestSink {
    updates: tokio::sync::mpsc::Sender<crate::model::RouteUpdate>,
    peers: tokio::sync::mpsc::Sender<(std::net::IpAddr, crate::model::PeerEventPayload)>,
    routers: tokio::sync::mpsc::Sender<(std::net::IpAddr, crate::model::RouterEventPayload)>,
    order: tokio::sync::mpsc::UnboundedSender<String>,
}

impl BmpEventSender for TestSink {
    fn send_route_update<'a>(
        &'a self,
        route: crate::model::RouteUpdate,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move {
            let kind = if route.update.synthetic {
                "update:synthetic_withdraw"
            } else if route.update.announced {
                "update:announce"
            } else {
                "update:withdraw"
            };
            self.updates
                .send(route)
                .await
                .map_err(|err| anyhow::anyhow!("{err}"))?;
            let _ = self.order.send(kind.to_string());
            Ok(())
        })
    }

    fn send_peer_event<'a>(
        &'a self,
        router_addr: std::net::IpAddr,
        event: crate::model::PeerEventPayload,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move {
            let kind = format!("peer:{}", event.state);
            self.peers
                .send((router_addr, event))
                .await
                .map_err(|err| anyhow::anyhow!("{err}"))?;
            let _ = self.order.send(kind);
            Ok(())
        })
    }

    fn send_router_event<'a>(
        &'a self,
        router_addr: std::net::IpAddr,
        event: crate::model::RouterEventPayload,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move {
            let kind = format!("router:{}", event.event);
            self.routers
                .send((router_addr, event))
                .await
                .map_err(|err| anyhow::anyhow!("{err}"))?;
            let _ = self.order.send(kind);
            Ok(())
        })
    }
}

struct TestReceivers {
    updates: tokio::sync::mpsc::Receiver<crate::model::RouteUpdate>,
    peers: tokio::sync::mpsc::Receiver<(std::net::IpAddr, crate::model::PeerEventPayload)>,
    routers: tokio::sync::mpsc::Receiver<(std::net::IpAddr, crate::model::RouterEventPayload)>,
    order: tokio::sync::mpsc::UnboundedReceiver<String>,
}

fn test_sink(update_cap: usize) -> (TestSink, TestReceivers) {
    let (updates_tx, updates_rx) = tokio::sync::mpsc::channel(update_cap);
    let (peers_tx, peers_rx) = tokio::sync::mpsc::channel(32);
    let (routers_tx, routers_rx) = tokio::sync::mpsc::channel(32);
    let (order_tx, order_rx) = tokio::sync::mpsc::unbounded_channel();
    (
        TestSink {
            updates: updates_tx,
            peers: peers_tx,
            routers: routers_tx,
            order: order_tx,
        },
        TestReceivers {
            updates: updates_rx,
            peers: peers_rx,
            routers: routers_rx,
            order: order_rx,
        },
    )
}

fn as_path_attr(asns: &[u32]) -> Vec<u8> {
    let mut value = vec![2, asns.len() as u8];
    for asn in asns {
        value.extend_from_slice(&asn.to_be_bytes());
    }
    let mut attr = vec![0x40, 2, value.len() as u8];
    attr.extend_from_slice(&value);
    attr
}

fn bgp_open_bytes(header_asn: u16, four_byte_asn: Option<u32>, bgp_id: [u8; 4]) -> Vec<u8> {
    let mut opt_params = Vec::new();
    if let Some(asn4) = four_byte_asn {
        // Optional Parameter type=2 (Capabilities), len=6: cap code=65 (4-octet AS), len=4, asn
        opt_params.extend_from_slice(&[2, 6, 65, 4]);
        opt_params.extend_from_slice(&asn4.to_be_bytes());
    }
    let mut msg = vec![255; 16];
    let total_len = (29 + opt_params.len()) as u16;
    msg.extend_from_slice(&total_len.to_be_bytes());
    msg.push(1); // OPEN
    msg.push(4); // BGP-4
    msg.extend_from_slice(&header_asn.to_be_bytes());
    msg.extend_from_slice(&90u16.to_be_bytes()); // hold time
    msg.extend_from_slice(&bgp_id);
    msg.push(opt_params.len() as u8);
    msg.extend_from_slice(&opt_params);
    msg
}

fn per_peer_header_bytes(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    peer_bgp_id: [u8; 4],
    timestamp_secs: u32,
) -> Vec<u8> {
    let mut peer = vec![0; 42];
    peer[0] = peer_type;
    peer[2..10].copy_from_slice(&distinguisher.to_be_bytes());
    peer[22..26].copy_from_slice(&peer_ip);
    peer[26..30].copy_from_slice(&peer_asn.to_be_bytes());
    peer[30..34].copy_from_slice(&peer_bgp_id);
    peer[34..38].copy_from_slice(&timestamp_secs.to_be_bytes());
    peer
}

fn peer_up_frame(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    sent_open: &[u8],
    received_open: &[u8],
) -> Bytes {
    let peer = per_peer_header_bytes(
        peer_type,
        distinguisher,
        peer_ip,
        peer_asn,
        peer_ip,
        1_893_456_000,
    );
    let mut body = vec![0; 20];
    body[12..16].copy_from_slice(&[192, 0, 2, 1]); // local_addr
    body[16..18].copy_from_slice(&17900u16.to_be_bytes());
    body[18..20].copy_from_slice(&179u16.to_be_bytes());
    body.extend_from_slice(sent_open);
    body.extend_from_slice(received_open);

    let mut frame = vec![3];
    frame.extend_from_slice(&((6 + peer.len() + body.len()) as u32).to_be_bytes());
    frame.push(3); // Peer Up
    frame.extend_from_slice(&peer);
    frame.extend_from_slice(&body);
    Bytes::from(frame)
}

fn peer_down_frame(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    reason: u8,
) -> Bytes {
    let peer = per_peer_header_bytes(
        peer_type,
        distinguisher,
        peer_ip,
        peer_asn,
        peer_ip,
        1_893_456_010,
    );
    let mut frame = vec![3];
    frame.extend_from_slice(&((6 + peer.len() + 1) as u32).to_be_bytes());
    frame.push(2); // Peer Down
    frame.extend_from_slice(&peer);
    frame.push(reason);
    Bytes::from(frame)
}

#[tokio::test]
async fn rejects_combined_nlri_before_sending_and_preserves_valid_controls() {
    use arancini_lib::state_store::memory::MemoryStore;
    let socket = "192.0.2.1:11019".parse().unwrap();
    let prefix = [24, 192, 0, 2];
    let (tx, mut rx_all) = test_sink(8193);
    let rx = &mut rx_all.updates;
    let mut exact = route_frame(&prefix.repeat(8192), &[], &[]);
    process_bmp_message::<MemoryStore, _>(None, tx.clone(), socket, "conn-test", &mut exact)
        .await
        .unwrap();
    for _ in 0..8192 {
        let route = rx.try_recv().unwrap();
        assert_eq!(route.path_id, None);
        assert!(route.update.announced);
        assert_eq!(route.update.prefix_len, 24);
        assert_eq!(
            route.update.prefix_addr,
            "::ffff:192.0.2.0".parse::<std::net::IpAddr>().unwrap()
        );
    }
    assert!(rx.try_recv().is_err());
    let mut path_prefixes = Vec::new();
    for ordinal in 0..8193u32 {
        let id = ordinal | 0xf000_0000;
        path_prefixes.extend_from_slice(&id.to_be_bytes());
        path_prefixes.push(0); // Synthetic default route with Add-Path.
    }
    let mut duplicate_mp = mp_attribute(14, 4096);
    duplicate_mp.extend_from_slice(&mp_attribute(15, 4097));
    let oversized = [
        route_frame(&prefix.repeat(8193), &[], &[]),
        route_frame(&prefix.repeat(4096), &prefix.repeat(4097), &[]),
        route_frame(&[], &[], &duplicate_mp),
        route_frame(
            &[],
            &[],
            &[mp_attribute(14, 4096), mp_attribute(14, 4097)].concat(),
        ),
        route_frame(&path_prefixes, &[], &[]),
        route_frame(&[], &[], &mp_attribute_with_nlri(0x90, 14, &path_prefixes)),
        route_frame(&[], &[], &mp_attribute_with_nlri(0x90, 15, &path_prefixes)),
    ];
    for mut frame in oversized {
        let error = process_bmp_message::<MemoryStore, _>(
            None,
            tx.clone(),
            socket,
            "conn-test",
            &mut frame,
        )
        .await
        .unwrap_err();
        assert!(
            error.to_string().contains("prefix count"),
            "wrong rejection: {error:#}"
        );
        assert!(
            rx.try_recv().is_err(),
            "oversized message partially published"
        );
    }
    let mut mp = mp_attribute(14, 1);
    mp.extend_from_slice(&mp_attribute(15, 1));
    let mut valid = route_frame(&prefix, &prefix, &mp);
    process_bmp_message::<MemoryStore, _>(None, tx, socket, "conn-test", &mut valid)
        .await
        .unwrap();
    let mut directions = Vec::new();
    for _ in 0..4 {
        directions.push(rx.try_recv().unwrap().update.announced);
    }
    assert_eq!(directions, [true, false, true, false]);
    assert!(rx.try_recv().is_err());
}

mod withdrawals;

#[test]
fn rejects_truncated_nlri_in_both_modes() {
    for mut bytes in [
        route_frame(&[0xfe, 1, 2], &[], &[]),
        route_frame(&[], &[0xfe, 1, 2], &[]),
        route_frame(&[], &[], &mp_attribute_with_nlri(0x90, 14, &[128, 0x20, 1])),
        route_frame(&[], &[], &mp_attribute_with_nlri(0x90, 15, &[128, 0x20, 1])),
        route_frame(&[], &[], &mp_attribute_with_nlri(0xd0, 14, &[128, 0x20, 1])),
        route_frame(&[], &[], &mp_attribute_with_nlri(0xd0, 15, &[128, 0x20, 1])),
    ] {
        let error = decode_bmp_message(&mut bytes).expect_err("no complete path or prefix");
        assert!(format!("{error:#}").contains("NLRI"), "{error:#}");
    }
}

#[hegel::test]
fn retries_route_monitoring_with_add_path(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let announce = tc.draw(gs::booleans());
    let multiprotocol = tc.draw(gs::booleans());
    if multiprotocol {
        // First octet >= 0x81 cannot describe a plain IPv6 prefix length (max 128).
        let id = tc.draw(gs::integers::<u32>()) | 0x8100_0000;
        let flags = if tc.draw(gs::booleans()) { 0xd0 } else { 0x90 };
        let kind = if announce { 14 } else { 15 };
        let mut nlri = id.to_be_bytes().to_vec();
        nlri.extend_from_slice(&[32, 0x20, 1, 0xd, 0xb8]);
        let mut frame = route_frame(&[], &[], &mp_attribute_with_nlri(flags, kind, &nlri));
        let decoded = decode_bmp_message(&mut frame).unwrap();
        let BmpMessageBody::RouteMonitoring(monitor) = decoded.message_body else {
            panic!("expected route monitoring");
        };
        let BgpMessage::Update(update) = monitor.bgp_message else {
            panic!("expected BGP update");
        };
        let nlri = if announce {
            update.attributes.get_reachable_nlri().expect("MP_REACH_NLRI")
        } else {
            update
                .attributes
                .get_unreachable_nlri()
                .expect("MP_UNREACH_NLRI")
        };
        assert_eq!(nlri.prefixes.len(), 1);
        assert_eq!(nlri.prefixes[0].path_id, Some(id));
        assert_eq!(nlri.prefixes[0].prefix.to_string(), "2001:db8::/32");
        assert!(frame.is_empty());
        return;
    }

    // The first octet cannot describe a plain IPv4 prefix length.
    let id = tc.draw(gs::integers::<u32>()) | 0x8000_0000;
    let mut nlri = id.to_be_bytes().to_vec();
    nlri.extend_from_slice(&[24, 203, 0, 113]);
    let mut frame = if announce {
        route_frame(&nlri, &[], &[])
    } else {
        route_frame(&[], &nlri, &[])
    };
    let decoded = decode_bmp_message(&mut frame).unwrap();
    let BmpMessageBody::RouteMonitoring(monitor) = decoded.message_body else {
        panic!("expected route monitoring");
    };
    let BgpMessage::Update(update) = monitor.bgp_message else {
        panic!("expected BGP update");
    };
    let prefixes = if announce {
        update.announced_prefixes
    } else {
        update.withdrawn_prefixes
    };
    assert_eq!(prefixes.len(), 1);
    assert_eq!(prefixes[0].path_id, Some(id));
    assert_eq!(prefixes[0].prefix.to_string(), "203.0.113.0/24");
    assert!(frame.is_empty());
}

#[test]
fn recovers_the_second_peer_open_when_its_length_exceeds_the_frame() {
    let local = bgp_open_bytes(64_512, None, [192, 0, 2, 1]);
    let peer = [192, 0, 2, 8];
    let mut remote = bgp_open_bytes(64_513, None, peer);
    // Declare two additional bytes without changing the BMP envelope.
    let overrun = u16::try_from(remote.len() + 2).unwrap();
    remote[16..18].copy_from_slice(&overrun.to_be_bytes());
    let mut frame = peer_up_frame(0, 0, peer, 64_513, &local, &remote);
    let decoded = decode_bmp_message(&mut frame).unwrap();
    let BmpMessageBody::PeerUpNotification(up) = decoded.message_body else {
        panic!("expected a peer up notification");
    };
    assert_eq!((up.local_port, up.remote_port), (17_900, 179));
    let BgpMessage::Open(open) = up.received_open else {
        panic!("expected the recovered OPEN");
    };
    assert_eq!(open.bgp_identifier.octets(), peer);
    assert_eq!(open.hold_time, 90);
    assert!(frame.is_empty());
}

#[test]
fn clamps_invalid_declared_open_length_for_placeholder_recovery() {
    assert_eq!(
        decode::fallback_bgp_open_consume_len(&Bytes::from_static(&[0; 40]), false).unwrap(),
        29
    );

    let mut oversized = [0u8; 64];
    oversized[16] = 0x20;
    oversized[17] = 0x00;
    assert_eq!(
        decode::fallback_bgp_open_consume_len(&Bytes::copy_from_slice(&oversized), false).unwrap(),
        64
    );
}

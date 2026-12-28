pub(super) fn bmp_frame(msg_type: u8, body: &[u8]) -> Vec<u8> {
    let mut frame = vec![3];
    let length = (6 + body.len()) as u32;
    frame.extend_from_slice(&length.to_be_bytes());
    frame.push(msg_type);
    frame.extend_from_slice(body);
    frame
}

pub(super) fn initiation_frame() -> Vec<u8> {
    let mut tlvs = Vec::new();
    for (tlv_type, value) in [
        (1u16, &b"Synthetic Edge Router"[..]),
        (2, b"edge-rtr-01.example"),
    ] {
        tlvs.extend_from_slice(&tlv_type.to_be_bytes());
        tlvs.extend_from_slice(&(value.len() as u16).to_be_bytes());
        tlvs.extend_from_slice(value);
    }
    bmp_frame(4, &tlvs)
}

pub(super) fn termination_frame() -> Vec<u8> {
    bmp_frame(5, &[])
}

pub(super) fn per_peer_header_bytes(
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

/// Only IPv6 unicast negotiates ADD-PATH. IPv4 NLRI remains untagged.
pub(super) fn v6_add_path_open(
    header_asn: u16,
    four_byte_asn: Option<u32>,
    bgp_id: [u8; 4],
    mode: u8,
) -> Vec<u8> {
    let mut msg = bgp_open_bytes(header_asn, four_byte_asn, bgp_id);
    let opt = [2, 6, 69, 4, 0, 2, 1, mode];
    msg[28] += opt.len() as u8;
    msg.extend_from_slice(&opt);
    let len = msg.len() as u16;
    msg[16..18].copy_from_slice(&len.to_be_bytes());
    msg
}

pub(super) fn bgp_open_bytes(
    header_asn: u16,
    four_byte_asn: Option<u32>,
    bgp_id: [u8; 4],
) -> Vec<u8> {
    let mut opt_params = Vec::new();
    if let Some(asn4) = four_byte_asn {
        opt_params.extend_from_slice(&[2, 6, 65, 4]);
        opt_params.extend_from_slice(&asn4.to_be_bytes());
    }
    let mut msg = vec![255; 16];
    let total_len = (29 + opt_params.len()) as u16;
    msg.extend_from_slice(&total_len.to_be_bytes());
    msg.push(1); // OPEN
    msg.push(4); // BGP-4
    msg.extend_from_slice(&header_asn.to_be_bytes());
    msg.extend_from_slice(&90u16.to_be_bytes());
    msg.extend_from_slice(&bgp_id);
    msg.push(opt_params.len() as u8);
    msg.extend_from_slice(&opt_params);
    msg
}

pub(super) fn peer_up_frame(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    sent_open: &[u8],
    received_open: &[u8],
) -> Vec<u8> {
    let peer = per_peer_header_bytes(
        peer_type,
        distinguisher,
        peer_ip,
        peer_asn,
        peer_ip,
        1_893_456_000,
    );
    let mut body = vec![0; 20];
    body[12..16].copy_from_slice(&[192, 0, 2, 1]);
    body[16..18].copy_from_slice(&17900u16.to_be_bytes());
    body[18..20].copy_from_slice(&179u16.to_be_bytes());
    body.extend_from_slice(sent_open);
    body.extend_from_slice(received_open);

    let mut frame = vec![3];
    frame.extend_from_slice(&((6 + peer.len() + body.len()) as u32).to_be_bytes());
    frame.push(3); // Peer Up
    frame.extend_from_slice(&peer);
    frame.extend_from_slice(&body);
    frame
}

pub(super) fn peer_down_frame(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    reason: u8,
) -> Vec<u8> {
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
    frame
}

pub(super) fn as_path_attr(asns: &[u32]) -> Vec<u8> {
    let mut value = vec![2, asns.len() as u8];
    for asn in asns {
        value.extend_from_slice(&asn.to_be_bytes());
    }
    let mut attr = vec![0x40, 2, value.len() as u8];
    attr.extend_from_slice(&value);
    attr
}

pub(super) fn mp_v6_add_path_attr(kind: u8, path_id: u32, prefix: &[u8]) -> Vec<u8> {
    let mut body = vec![0, 2, 1];
    if kind == 14 {
        body.push(16);
        body.extend_from_slice(&[0x20, 1, 0xd, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
        body.push(0);
    }
    body.extend_from_slice(&path_id.to_be_bytes());
    body.extend_from_slice(prefix);
    let mut attr = vec![0x90, kind];
    attr.extend_from_slice(&(body.len() as u16).to_be_bytes());
    attr.extend_from_slice(&body);
    attr
}

pub(super) fn route_frame(
    peer_type: u8,
    distinguisher: u64,
    peer_ip: [u8; 4],
    peer_asn: u32,
    announced: &[u8],
    withdrawn: &[u8],
    attributes: &[u8],
) -> Vec<u8> {
    let mut bgp = vec![255; 16];
    bgp.extend_from_slice(
        &((23 + announced.len() + withdrawn.len() + attributes.len()) as u16).to_be_bytes(),
    );
    bgp.push(2); // UPDATE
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
        1_893_456_005,
    );
    let mut frame = vec![3];
    frame.extend_from_slice(&((6 + peer.len() + bgp.len()) as u32).to_be_bytes());
    frame.push(0); // Route Monitoring
    frame.extend_from_slice(&peer);
    frame.extend_from_slice(&bgp);
    frame
}

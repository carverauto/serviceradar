//! End-to-end synthetic PCAP and PCAPNG replay tests for `serviceradar-netprobe`.
//!
//! All packets are synthesized programmatically from RFC 5737 documentation IPs
//! (`192.0.2.x`, `198.51.100.x`, `203.0.113.x`), RFC 3849 IPv6 (`2001:db8::x`),
//! locally administered Ethernet MACs (`02:00:00:...`), and RFC 7042
//! documentation MACs (`00:00:5e:00:53:...` where global MAC anchoring applies).

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::process::Command;

use serviceradar_netprobe::classifier::DISAGREEMENT_CONFIDENCE_CAP;
use serviceradar_netprobe::dpi::ot::dnp3::crc16_dnp;
use serviceradar_netprobe::pcap_replay::{
    HostReplaySummary, LINKTYPE_ETHERNET, LINKTYPE_LINUX_SLL, LINKTYPE_LINUX_SLL2, LINKTYPE_NULL,
    LINKTYPE_RAW, ReplayOptions, ReplayReport, replay_bytes,
};

fn eth_ipv4_tcp(
    src_mac: [u8; 6],
    src_ip: [u8; 4],
    dst_ip: [u8; 4],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
) -> Vec<u8> {
    eth_wrap(
        src_mac,
        0x0800,
        &ipv4_tcp(src_ip, dst_ip, src_port, dst_port, payload),
    )
}

fn eth_ipv4_udp(
    src_mac: [u8; 6],
    src_ip: [u8; 4],
    dst_ip: [u8; 4],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
) -> Vec<u8> {
    eth_wrap(
        src_mac,
        0x0800,
        &ipv4_udp(src_ip, dst_ip, src_port, dst_port, payload),
    )
}

fn eth_wrap(src_mac: [u8; 6], ethertype: u16, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(14 + payload.len());
    frame.extend_from_slice(&[0x02, 0x00, 0x00, 0x00, 0x00, 0xff]);
    frame.extend_from_slice(&src_mac);
    frame.extend_from_slice(&ethertype.to_be_bytes());
    frame.extend_from_slice(payload);
    frame
}

fn eth_vlan_wrap(src_mac: [u8; 6], vlan_id: u16, ethertype: u16, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(18 + payload.len());
    frame.extend_from_slice(&[0x02, 0x00, 0x00, 0x00, 0x00, 0xff]);
    frame.extend_from_slice(&src_mac);
    frame.extend_from_slice(&0x8100u16.to_be_bytes());
    frame.extend_from_slice(&vlan_id.to_be_bytes());
    frame.extend_from_slice(&ethertype.to_be_bytes());
    frame.extend_from_slice(payload);
    frame
}

fn ipv4_tcp(
    src_ip: [u8; 4],
    dst_ip: [u8; 4],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
) -> Vec<u8> {
    let total = 20 + 20 + payload.len();
    let mut pkt = ipv4_header(src_ip, dst_ip, 6, total);
    pkt.extend_from_slice(&src_port.to_be_bytes());
    pkt.extend_from_slice(&dst_port.to_be_bytes());
    pkt.extend_from_slice(&1u32.to_be_bytes());
    pkt.extend_from_slice(&2u32.to_be_bytes());
    pkt.extend_from_slice(&[0x50, 0x18]);
    pkt.extend_from_slice(&64_240u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(payload);
    pkt
}

fn ipv4_udp(
    src_ip: [u8; 4],
    dst_ip: [u8; 4],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
) -> Vec<u8> {
    let udp_len = (8 + payload.len()) as u16;
    let total = 20 + usize::from(udp_len);
    let mut pkt = ipv4_header(src_ip, dst_ip, 17, total);
    pkt.extend_from_slice(&src_port.to_be_bytes());
    pkt.extend_from_slice(&dst_port.to_be_bytes());
    pkt.extend_from_slice(&udp_len.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(payload);
    pkt
}

fn ipv6_udp(
    src_ip: [u8; 16],
    dst_ip: [u8; 16],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
) -> Vec<u8> {
    let udp_len = (8 + payload.len()) as u16;
    let mut pkt = Vec::with_capacity(40 + usize::from(udp_len));
    pkt.extend_from_slice(&[0x60, 0x00, 0x00, 0x00]);
    pkt.extend_from_slice(&udp_len.to_be_bytes());
    pkt.push(17);
    pkt.push(64);
    pkt.extend_from_slice(&src_ip);
    pkt.extend_from_slice(&dst_ip);
    pkt.extend_from_slice(&src_port.to_be_bytes());
    pkt.extend_from_slice(&dst_port.to_be_bytes());
    pkt.extend_from_slice(&udp_len.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(payload);
    pkt
}

fn ipv4_header(src_ip: [u8; 4], dst_ip: [u8; 4], proto: u8, total_len: usize) -> Vec<u8> {
    let mut hdr = Vec::with_capacity(total_len);
    hdr.extend_from_slice(&[0x45, 0x00]);
    hdr.extend_from_slice(&(total_len as u16).to_be_bytes());
    hdr.extend_from_slice(&[0x00, 0x01, 0x40, 0x00, 64, proto, 0x00, 0x00]);
    hdr.extend_from_slice(&src_ip);
    hdr.extend_from_slice(&dst_ip);
    hdr
}

fn sll_wrap(src_mac: [u8; 6], proto: u16, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(16 + payload.len());
    frame.extend_from_slice(&0u16.to_be_bytes());
    frame.extend_from_slice(&1u16.to_be_bytes());
    frame.extend_from_slice(&6u16.to_be_bytes());
    frame.extend_from_slice(&src_mac);
    frame.extend_from_slice(&[0u8; 2]);
    frame.extend_from_slice(&proto.to_be_bytes());
    frame.extend_from_slice(payload);
    frame
}

fn sll2_wrap(src_mac: [u8; 6], proto: u16, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(20 + payload.len());
    frame.extend_from_slice(&proto.to_be_bytes());
    frame.extend_from_slice(&0u16.to_be_bytes());
    frame.extend_from_slice(&1u32.to_be_bytes());
    frame.extend_from_slice(&1u16.to_be_bytes());
    frame.push(0);
    frame.push(6);
    frame.extend_from_slice(&src_mac);
    frame.extend_from_slice(&[0u8; 2]);
    frame.extend_from_slice(payload);
    frame
}

fn build_pcap(
    big_endian: bool,
    nanos: bool,
    link_type: u32,
    packets: &[(u32, u32, Vec<u8>)],
) -> Vec<u8> {
    let magic: u32 = if nanos { 0xa1b2_3c4d } else { 0xa1b2_c3d4 };
    let push_u16 = |buf: &mut Vec<u8>, v: u16| {
        if big_endian {
            buf.extend_from_slice(&v.to_be_bytes());
        } else {
            buf.extend_from_slice(&v.to_le_bytes());
        }
    };
    let push_u32 = |buf: &mut Vec<u8>, v: u32| {
        if big_endian {
            buf.extend_from_slice(&v.to_be_bytes());
        } else {
            buf.extend_from_slice(&v.to_le_bytes());
        }
    };
    let mut out = Vec::new();
    push_u32(&mut out, magic);
    push_u16(&mut out, 2);
    push_u16(&mut out, 4);
    push_u32(&mut out, 0);
    push_u32(&mut out, 0);
    push_u32(&mut out, 65_535);
    push_u32(&mut out, link_type);
    for (sec, frac, data) in packets {
        push_u32(&mut out, *sec);
        push_u32(&mut out, *frac);
        push_u32(&mut out, data.len() as u32);
        push_u32(&mut out, data.len() as u32);
        out.extend_from_slice(data);
    }
    out
}

fn build_pcapng(
    big_endian: bool,
    link_type: u32,
    ts_resol: Option<u8>,
    epb_packets: &[(u64, Vec<u8>)],
    spb_packets: &[Vec<u8>],
) -> Vec<u8> {
    let push_u16 = |buf: &mut Vec<u8>, v: u16| {
        if big_endian {
            buf.extend_from_slice(&v.to_be_bytes());
        } else {
            buf.extend_from_slice(&v.to_le_bytes());
        }
    };
    let push_u32 = |buf: &mut Vec<u8>, v: u32| {
        if big_endian {
            buf.extend_from_slice(&v.to_be_bytes());
        } else {
            buf.extend_from_slice(&v.to_le_bytes());
        }
    };
    let wrap_block = |out: &mut Vec<u8>, block_type: u32, body: &[u8]| {
        let total_len = (12 + body.len()) as u32;
        push_u32(out, block_type);
        push_u32(out, total_len);
        out.extend_from_slice(body);
        push_u32(out, total_len);
    };

    let mut out = Vec::new();
    let mut shb_body = Vec::new();
    push_u32(&mut shb_body, 0x1a2b_3c4d);
    push_u16(&mut shb_body, 1);
    push_u16(&mut shb_body, 0);
    push_u32(&mut shb_body, 0xffff_ffff);
    push_u32(&mut shb_body, 0xffff_ffff);
    wrap_block(&mut out, 0x0a0d_0d0a, &shb_body);

    let mut idb_body = Vec::new();
    push_u16(&mut idb_body, link_type as u16);
    push_u16(&mut idb_body, 0);
    push_u32(&mut idb_body, 65_535);
    if let Some(resol) = ts_resol {
        push_u16(&mut idb_body, 9);
        push_u16(&mut idb_body, 1);
        idb_body.extend_from_slice(&[resol, 0, 0, 0]);
        push_u16(&mut idb_body, 0);
        push_u16(&mut idb_body, 0);
    }
    wrap_block(&mut out, 0x0000_0001, &idb_body);

    for (ts, data) in epb_packets {
        let mut body = Vec::new();
        push_u32(&mut body, 0);
        push_u32(&mut body, (*ts >> 32) as u32);
        push_u32(&mut body, *ts as u32);
        push_u32(&mut body, data.len() as u32);
        push_u32(&mut body, data.len() as u32);
        body.extend_from_slice(data);
        while body.len() % 4 != 0 {
            body.push(0);
        }
        wrap_block(&mut out, 0x0000_0006, &body);
    }
    for data in spb_packets {
        let mut body = Vec::new();
        push_u32(&mut body, data.len() as u32);
        body.extend_from_slice(data);
        while body.len() % 4 != 0 {
            body.push(0);
        }
        wrap_block(&mut out, 0x0000_0003, &body);
    }
    out
}

fn modbus_mei_response() -> Vec<u8> {
    let mut pdu = vec![0x2b, 0x0e, 0x01, 0x01, 0x00, 0x00, 0x03];
    for (id, val) in [
        (0x00u8, b"ExamplePLC" as &[u8]),
        (0x01u8, b"MOD-200"),
        (0x02u8, b"1.4.2"),
    ] {
        pdu.push(id);
        pdu.push(val.len() as u8);
        pdu.extend_from_slice(val);
    }
    let len = (1 + pdu.len()) as u16;
    let mut frame = vec![0x00, 0x01, 0x00, 0x00];
    frame.extend_from_slice(&len.to_be_bytes());
    frame.push(0x01);
    frame.extend_from_slice(&pdu);
    frame
}

fn s7comm_szl_0011_response() -> Vec<u8> {
    let params = [
        0x00, 0x01, 0x12, 0x08, 0x12, 0x84, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
    ];
    let mut rec = vec![0x00, 0x07];
    let mut code = b"EX-1500-ORDER-0001".to_vec();
    code.resize(20, b' ');
    rec.extend_from_slice(&code);
    rec.extend_from_slice(&[0x00, 0x00, 0x00, 0x02, 0x09, 0x04]);

    let mut data = vec![0xff, 0x09];
    data.extend_from_slice(&((8 + rec.len()) as u16).to_be_bytes());
    data.extend_from_slice(&0x0011u16.to_be_bytes());
    data.extend_from_slice(&0x0000u16.to_be_bytes());
    data.extend_from_slice(&(rec.len() as u16).to_be_bytes());
    data.extend_from_slice(&1u16.to_be_bytes());
    data.extend_from_slice(&rec);

    let mut s7 = vec![0x32, 0x07, 0x00, 0x00, 0x00, 0x01];
    s7.extend_from_slice(&(params.len() as u16).to_be_bytes());
    s7.extend_from_slice(&(data.len() as u16).to_be_bytes());
    s7.extend_from_slice(&params);
    s7.extend_from_slice(&data);

    let total = (4 + 3 + s7.len()) as u16;
    let mut out = vec![0x03, 0x00];
    out.extend_from_slice(&total.to_be_bytes());
    out.extend_from_slice(&[0x02, 0xf0, 0x80]);
    out.extend_from_slice(&s7);
    out
}

fn dnp3_outstation_frame() -> Vec<u8> {
    let mut frame = vec![0x05, 0x64, 5, 0x40]; // DIR=0 (outstation), PRM=1, FC=0
    frame.extend_from_slice(&1u16.to_le_bytes());
    frame.extend_from_slice(&10u16.to_le_bytes());
    let crc = crc16_dnp(&frame);
    frame.extend_from_slice(&crc.to_le_bytes());
    frame
}

fn bacnet_i_am_frame() -> Vec<u8> {
    let mut apdu = vec![
        0x10, 0x00, // Unconfirmed I-Am
        0xc4, 0x02, 0x00, 0x00, 0x2a, // Device object 42
        0x22, 0x05, 0xc4, // max APDU 1476
        0x91, 0x03, // no segmentation
        0x21, 0x05, // vendor ID 5
    ];
    let mut npdu = vec![0x01, 0x00];
    npdu.append(&mut apdu);
    let bvlc_len = (4 + npdu.len()) as u16;
    let mut out = vec![0x81, 0x0a];
    out.extend_from_slice(&bvlc_len.to_be_bytes());
    out.extend_from_slice(&npdu);
    out
}

fn enip_list_identity_plc() -> Vec<u8> {
    let name = b"ExamplePLC-20";
    let mut item = Vec::new();
    item.extend_from_slice(&1u16.to_le_bytes());
    item.extend_from_slice(&[0u8; 16]);
    item.extend_from_slice(&1u16.to_le_bytes());
    item.extend_from_slice(&0x000eu16.to_le_bytes()); // PLC
    item.extend_from_slice(&0x0042u16.to_le_bytes());
    item.extend_from_slice(&[3, 1, 0x60, 0x00]);
    item.extend_from_slice(&0x0000_0001u32.to_le_bytes());
    item.push(name.len() as u8);
    item.extend_from_slice(name);
    item.push(0);

    let mut body = Vec::new();
    body.extend_from_slice(&1u16.to_le_bytes());
    body.extend_from_slice(&0x000cu16.to_le_bytes());
    body.extend_from_slice(&(item.len() as u16).to_le_bytes());
    body.extend_from_slice(&item);

    let mut frame = Vec::new();
    frame.extend_from_slice(&0x0063u16.to_le_bytes());
    frame.extend_from_slice(&(body.len() as u16).to_le_bytes());
    frame.extend_from_slice(&[0u8; 20]);
    frame.extend_from_slice(&body);
    frame
}

fn opc_ua_ack_frame() -> Vec<u8> {
    let mut frame = b"ACKF".to_vec();
    frame.extend_from_slice(&28u32.to_le_bytes());
    frame.extend_from_slice(&0u32.to_le_bytes()); // protocol version
    frame.extend_from_slice(&65_536u32.to_le_bytes());
    frame.extend_from_slice(&65_536u32.to_le_bytes());
    frame.extend_from_slice(&0u32.to_le_bytes());
    frame.extend_from_slice(&0u32.to_le_bytes());
    frame
}

fn iec104_monitor_i_frame() -> Vec<u8> {
    // 0x68, len=14, cf=[0,0,0,0], ASDU type=1 (M_SP_NA_1), VSQ=1, COT=3, OA=0, CA=1, IOA=1, SIQ=0
    vec![
        0x68, 0x0e, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
        0x00,
    ]
}

fn profinet_dcp_io_device_eth(src_mac: [u8; 6]) -> Vec<u8> {
    let vendor_val = b"ExampleIO-200";
    let mut blocks = vec![0x02, 0x01, 0x00, vendor_val.len() as u8];
    blocks.extend_from_slice(vendor_val);
    if vendor_val.len() & 1 == 1 {
        blocks.push(0);
    }
    blocks.extend_from_slice(&[0x02, 0x03, 0x00, 0x04, 0x00, 0x2a, 0x01, 0x05]);
    blocks.extend_from_slice(&[0x02, 0x04, 0x00, 0x04, 0x00, 0x00, 0x01, 0x00]);

    let mut dcp = vec![0xfe, 0xff, 0x05, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00];
    dcp.extend_from_slice(&(blocks.len() as u16).to_be_bytes());
    dcp.extend_from_slice(&blocks);

    let mut eth = vec![0x01, 0x0e, 0xcf, 0x00, 0x00, 0x00];
    eth.extend_from_slice(&src_mac);
    eth.extend_from_slice(&0x8892u16.to_be_bytes());
    eth.extend_from_slice(&dcp);
    eth
}

fn cea852_data_packet() -> Vec<u8> {
    let inner = [0x00, 0x01, 0x02, 0x03];
    let total = (20 + inner.len()) as u16;
    let mut pkt = Vec::with_capacity(total as usize);
    pkt.extend_from_slice(&total.to_be_bytes());
    pkt.extend_from_slice(&[0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]);
    pkt.extend_from_slice(&1u32.to_be_bytes());
    pkt.extend_from_slice(&2u32.to_be_bytes());
    pkt.extend_from_slice(&0u32.to_be_bytes());
    pkt.extend_from_slice(&inner);
    pkt
}

fn onvif_probe_match() -> &'static [u8] {
    br#"<?xml version="1.0" encoding="UTF-8"?><env:Envelope><env:Body><d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types><d:Scopes>onvif://www.onvif.org/hardware/ExampleCam-50</d:Scopes></d:ProbeMatch></d:ProbeMatches></env:Body></env:Envelope>"#
}

fn sip_yealink_register() -> &'static [u8] {
    b"REGISTER sip:example.invalid SIP/2.0\r\nVia: SIP/2.0/UDP 198.51.100.11:5060;branch=z9hG4bK1\r\nUser-Agent: Yealink SIP-T46U 66.86.0.1\r\nContent-Length: 0\r\n\r\n"
}

fn ipp_binary_request() -> Vec<u8> {
    // IPP 2.0, Get-Printer-Attributes (0x000B), req_id=1, operation-attributes-tag (0x01), end (0x03)
    vec![0x02, 0x00, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x01, 0x03]
}

fn synthetic_fleet_frames() -> Vec<(u32, u32, Vec<u8>)> {
    let scada = [192, 0, 2, 100];
    let mut pkts = Vec::new();
    let mut push = |sec: u32, frame: Vec<u8>| pkts.push((sec, 500_000, frame));

    push(
        1_700_000_000,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 1],
            [192, 0, 2, 10],
            scada,
            502,
            50_001,
            &modbus_mei_response(),
        ),
    );
    push(
        1_700_000_001,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 2],
            [192, 0, 2, 11],
            scada,
            102,
            50_002,
            &s7comm_szl_0011_response(),
        ),
    );
    push(
        1_700_000_002,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 3],
            [192, 0, 2, 12],
            scada,
            20000,
            50_003,
            &dnp3_outstation_frame(),
        ),
    );
    push(
        1_700_000_003,
        eth_ipv4_udp(
            [0x02, 0, 0, 0, 0, 4],
            [192, 0, 2, 13],
            [255, 255, 255, 255],
            47808,
            47808,
            &bacnet_i_am_frame(),
        ),
    );
    push(
        1_700_000_004,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 5],
            [192, 0, 2, 14],
            scada,
            44818,
            50_005,
            &enip_list_identity_plc(),
        ),
    );
    push(
        1_700_000_005,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 6],
            [192, 0, 2, 15],
            scada,
            4840,
            50_006,
            &opc_ua_ack_frame(),
        ),
    );
    push(
        1_700_000_006,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 7],
            [192, 0, 2, 16],
            scada,
            2404,
            50_007,
            &iec104_monitor_i_frame(),
        ),
    );
    push(
        1_700_000_007,
        profinet_dcp_io_device_eth([0x00, 0x00, 0x5e, 0x00, 0x53, 0x44]),
    );
    push(
        1_700_000_008,
        eth_ipv4_udp(
            [0x02, 0, 0, 0, 0, 8],
            [192, 0, 2, 17],
            scada,
            1628,
            1628,
            &cea852_data_packet(),
        ),
    );
    push(
        1_700_000_009,
        eth_ipv4_udp(
            [0x02, 0, 0, 0, 0, 9],
            [198, 51, 100, 10],
            [239, 255, 255, 250],
            3702,
            3702,
            onvif_probe_match(),
        ),
    );
    push(
        1_700_000_010,
        eth_ipv4_udp(
            [0x02, 0, 0, 0, 0, 10],
            [198, 51, 100, 11],
            [198, 51, 100, 1],
            5060,
            5060,
            sip_yealink_register(),
        ),
    );
    push(
        1_700_000_011,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 11],
            [203, 0, 113, 1],
            [198, 51, 100, 12],
            51_000,
            631,
            &ipp_binary_request(),
        ),
    );
    // Disagreement host: both Modbus TCP PLC and SIP VoIP phone evidence.
    push(
        1_700_000_012,
        eth_ipv4_tcp(
            [0x02, 0, 0, 0, 0, 12],
            [203, 0, 113, 99],
            scada,
            502,
            50_099,
            &modbus_mei_response(),
        ),
    );
    push(
        1_700_000_013,
        eth_ipv4_udp(
            [0x02, 0, 0, 0, 0, 12],
            [203, 0, 113, 99],
            [198, 51, 100, 1],
            5060,
            5060,
            sip_yealink_register(),
        ),
    );
    pkts
}

fn hosts_by_key(report: &ReplayReport) -> BTreeMap<&str, &HostReplaySummary> {
    report
        .hosts
        .iter()
        .map(|h| (h.host_key.as_str(), h))
        .collect()
}

fn assert_fleet_classifications(report: &ReplayReport) {
    assert_eq!(report.packets_read, 14);
    assert_eq!(report.packets_parsed, 14);
    assert_eq!(report.packets_skipped, 0);
    let hosts = hosts_by_key(report);

    let cases = [
        (
            "192.0.2.10",
            "plc",
            "modbus_server",
            None,
            Some(1),
            "modbus_tcp",
        ),
        (
            "192.0.2.11",
            "plc",
            "s7_plc",
            Some("Siemens"),
            Some(1),
            "s7comm",
        ),
        (
            "192.0.2.12",
            "rtu",
            "dnp3_outstation",
            None,
            Some(1),
            "dnp3",
        ),
        (
            "192.0.2.13",
            "bms_controller",
            "bacnet_controller",
            None,
            Some(1),
            "bacnet_ip",
        ),
        (
            "192.0.2.14",
            "plc",
            "cip_plc",
            None,
            Some(1),
            "ethernet_ip_cip",
        ),
        (
            "192.0.2.15",
            "opc_ua_server",
            "opc_ua_server",
            None,
            Some(2),
            "opc_ua",
        ),
        (
            "192.0.2.16",
            "ied",
            "iec104_outstation",
            None,
            Some(1),
            "iec104",
        ),
        (
            "00:00:5e:00:53:44",
            "io_adapter",
            "profinet_io_device",
            None,
            Some(0),
            "profinet_dcp",
        ),
        (
            "192.0.2.17",
            "bms_controller",
            "lonworks_node",
            None,
            Some(1),
            "cea852_lonworks",
        ),
        (
            "198.51.100.10",
            "ip_camera",
            "video_camera",
            None,
            None,
            "onvif",
        ),
        (
            "198.51.100.11",
            "voip_phone",
            "voip_handset",
            Some("Yealink"),
            None,
            "sip",
        ),
        (
            "198.51.100.12",
            "printer",
            "network_printer",
            None,
            None,
            "ipp",
        ),
    ];
    for (key, class, role, vendor, purdue, proto) in cases {
        let host = hosts.get(key).unwrap_or_else(|| {
            panic!(
                "missing host {key}; got {:?}",
                hosts.keys().collect::<Vec<_>>()
            )
        });
        assert_eq!(host.device_class.as_deref(), Some(class), "class for {key}");
        assert_eq!(host.device_role.as_deref(), Some(role), "role for {key}");
        if let Some(expected_vendor) = vendor {
            assert_eq!(
                host.vendor_name.as_deref(),
                Some(expected_vendor),
                "vendor for {key}"
            );
        }
        assert_eq!(host.purdue_level, purdue, "purdue for {key}");
        assert!(
            host.discovered_protocols.iter().any(|p| p == proto),
            "expected protocol {proto} on {key}, got {:?}",
            host.discovered_protocols
        );
        assert!(!host.disagreement, "unexpected disagreement on {key}");
    }

    assert_eq!(
        hosts["192.0.2.11"].firmware_version.as_deref(),
        Some("V2.9.4")
    );
    let conflict = hosts["203.0.113.99"];
    assert!(
        conflict.disagreement,
        "expected disagreement flag on 203.0.113.99"
    );
    assert!(
        conflict.confidence.expect("confidence present") <= DISAGREEMENT_CONFIDENCE_CAP,
        "confidence must be capped on disagreement: {:?}",
        conflict.confidence
    );
}

#[test]
fn replays_classic_pcap_all_byte_orders_and_resolutions() {
    let frames = synthetic_fleet_frames();
    for (big_endian, nanos) in [(false, false), (true, false), (false, true), (true, true)] {
        let bytes = build_pcap(big_endian, nanos, LINKTYPE_ETHERNET, &frames);
        let report = replay_bytes(&bytes, ReplayOptions::bundled().unwrap()).expect("replay pcap");
        assert_eq!(report.format, "pcap");
        assert_eq!(report.duration_ms, 13_000);
        assert_fleet_classifications(&report);
    }
}

#[test]
fn replays_pcapng_le_be_epb_and_spb() {
    let frames = synthetic_fleet_frames();
    let epb: Vec<(u64, Vec<u8>)> = frames
        .iter()
        .take(12)
        .map(|(sec, frac, data)| {
            (
                u64::from(*sec) * 1_000_000_000 + u64::from(*frac),
                data.clone(),
            )
        })
        .collect();
    let spb: Vec<Vec<u8>> = frames
        .iter()
        .skip(12)
        .map(|(_, _, data)| data.clone())
        .collect();
    for big_endian in [false, true] {
        let bytes = build_pcapng(big_endian, LINKTYPE_ETHERNET, Some(9), &epb, &spb);
        let report =
            replay_bytes(&bytes, ReplayOptions::bundled().unwrap()).expect("replay pcapng");
        assert_eq!(report.format, "pcapng");
        assert_eq!(report.duration_ms, 11_000);
        assert_fleet_classifications(&report);
    }
}

#[test]
fn decodes_raw_sll_sll2_vlan_and_ipv6_frames() {
    let raw_bytes = build_pcap(
        false,
        false,
        LINKTYPE_RAW,
        &[
            (
                1_700_000_000,
                0,
                ipv4_tcp(
                    [192, 0, 2, 20],
                    [192, 0, 2, 100],
                    502,
                    50_010,
                    &modbus_mei_response(),
                ),
            ),
            (
                1_700_000_001,
                0,
                ipv6_udp(
                    [
                        0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x21,
                    ],
                    [0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x0c],
                    47808,
                    47808,
                    &bacnet_i_am_frame(),
                ),
            ),
        ],
    );
    let raw_report = replay_bytes(&raw_bytes, ReplayOptions::bundled().unwrap()).unwrap();
    let raw_hosts = hosts_by_key(&raw_report);
    assert_eq!(raw_hosts["192.0.2.20"].device_class.as_deref(), Some("plc"));
    assert_eq!(
        raw_hosts["2001:db8::21"].device_class.as_deref(),
        Some("bms_controller")
    );

    let sll_bytes = build_pcap(
        false,
        false,
        LINKTYPE_LINUX_SLL,
        &[(
            1_700_000_000,
            0,
            sll_wrap(
                [0x02, 0, 0, 0, 0, 0x30],
                0x0800,
                &ipv4_tcp(
                    [192, 0, 2, 30],
                    [192, 0, 2, 100],
                    102,
                    50_011,
                    &s7comm_szl_0011_response(),
                ),
            ),
        )],
    );
    let sll_report = replay_bytes(&sll_bytes, ReplayOptions::bundled().unwrap()).unwrap();
    assert_eq!(
        hosts_by_key(&sll_report)["192.0.2.30"]
            .vendor_name
            .as_deref(),
        Some("Siemens")
    );

    let sll2_bytes = build_pcap(
        false,
        false,
        LINKTYPE_LINUX_SLL2,
        &[(
            1_700_000_000,
            0,
            sll2_wrap(
                [0x00, 0x00, 0x5e, 0x00, 0x53, 0x45],
                0x8892,
                &profinet_dcp_io_device_eth([0x00, 0x00, 0x5e, 0x00, 0x53, 0x45])[14..],
            ),
        )],
    );
    let sll2_report = replay_bytes(&sll2_bytes, ReplayOptions::bundled().unwrap()).unwrap();
    assert_eq!(
        hosts_by_key(&sll2_report)["00:00:5e:00:53:45"]
            .device_class
            .as_deref(),
        Some("io_adapter")
    );

    let vlan_bytes = build_pcap(
        false,
        false,
        LINKTYPE_ETHERNET,
        &[(
            1_700_000_000,
            0,
            eth_vlan_wrap(
                [0x02, 0, 0, 0, 0, 0x40],
                100,
                0x0800,
                &ipv4_udp(
                    [198, 51, 100, 40],
                    [198, 51, 100, 1],
                    5060,
                    5060,
                    sip_yealink_register(),
                ),
            ),
        )],
    );
    let vlan_report = replay_bytes(&vlan_bytes, ReplayOptions::bundled().unwrap()).unwrap();
    assert_eq!(
        hosts_by_key(&vlan_report)["198.51.100.40"]
            .device_class
            .as_deref(),
        Some("voip_phone")
    );

    let mut null_payload = 2u32.to_le_bytes().to_vec(); // BSD AF_INET loopback
    null_payload.extend_from_slice(&ipv4_tcp(
        [192, 0, 2, 50],
        [192, 0, 2, 100],
        4840,
        50_050,
        &opc_ua_ack_frame(),
    ));
    let null_bytes = build_pcap(
        false,
        false,
        LINKTYPE_NULL,
        &[(1_700_000_000, 0, null_payload)],
    );
    let null_report = replay_bytes(&null_bytes, ReplayOptions::bundled().unwrap()).unwrap();
    assert_eq!(
        hosts_by_key(&null_report)["192.0.2.50"]
            .device_class
            .as_deref(),
        Some("opc_ua_server")
    );
}

#[test]
fn rejects_bad_headers_and_skips_truncated_records_without_panicking() {
    assert!(replay_bytes(b"NOPE", ReplayOptions::bundled().unwrap()).is_err());
    assert!(
        replay_bytes(
            &[0xd4, 0xc3, 0xb2, 0xa1, 0x00],
            ReplayOptions::bundled().unwrap()
        )
        .is_err()
    );

    let mut bad_bom = vec![0x0a, 0x0d, 0x0d, 0x0a, 28, 0, 0, 0, 0xde, 0xad, 0xbe, 0xef];
    bad_bom.resize(28, 0);
    assert!(replay_bytes(&bad_bom, ReplayOptions::bundled().unwrap()).is_err());

    let mut trunc_pcap = build_pcap(
        false,
        false,
        LINKTYPE_ETHERNET,
        &synthetic_fleet_frames()[..1],
    );
    trunc_pcap.extend_from_slice(&[0x01, 0x02, 0x03, 0x04]);
    let report = replay_bytes(&trunc_pcap, ReplayOptions::bundled().unwrap()).unwrap();
    assert_eq!(report.packets_parsed, 1);
    assert_eq!(report.packets_skipped, 1);

    let mut bad_trailer = build_pcapng(false, LINKTYPE_ETHERNET, None, &[], &[]);
    bad_trailer.extend_from_slice(&6u32.to_le_bytes());
    bad_trailer.extend_from_slice(&12u32.to_le_bytes());
    bad_trailer.extend_from_slice(&99u32.to_le_bytes()); // mismatched trailer length
    let ng_report = replay_bytes(&bad_trailer, ReplayOptions::bundled().unwrap()).unwrap();
    assert_eq!(ng_report.packets_skipped, 1);
}

#[test]
fn netprobe_replay_cli_auto_detects_magic_and_supports_custom_rules() {
    let bin = PathBuf::from(std::env::var("NETPROBE_BINARY").expect("NETPROBE_BINARY set"));
    let dir = tempfile::tempdir().expect("tempdir");

    // Deliberately write PCAPNG bytes with a `.pcap` extension to prove magic-byte detection.
    let frames = synthetic_fleet_frames();
    let epb: Vec<(u64, Vec<u8>)> = frames
        .iter()
        .map(|(sec, frac, data)| (u64::from(*sec) * 1_000_000 + u64::from(*frac), data.clone()))
        .collect();
    let pcap_path = dir.path().join("misnamed.pcap");
    std::fs::write(
        &pcap_path,
        build_pcapng(false, LINKTYPE_ETHERNET, None, &epb, &[]),
    )
    .unwrap();

    let out = Command::new(&bin)
        .args([
            "replay",
            "--pcap",
            pcap_path.to_str().unwrap(),
            "--format",
            "json",
        ])
        .output()
        .expect("run netprobe replay json");
    assert!(
        out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: ReplayReport = serde_json::from_slice(&out.stdout).expect("valid json report");
    assert_eq!(report.format, "pcapng");
    assert_fleet_classifications(&report);

    let table_out = Command::new(&bin)
        .args([
            "replay",
            "--pcap",
            pcap_path.to_str().unwrap(),
            "--format",
            "table",
        ])
        .output()
        .expect("run netprobe replay table");
    assert!(table_out.status.success());
    let table_text = String::from_utf8(table_out.stdout).unwrap();
    assert!(table_text.contains("192.0.2.11"));
    assert!(table_text.contains("s7_plc"));

    let custom_rules = dir.path().join("custom_rules.json");
    std::fs::write(
        &custom_rules,
        r#"{
  "schema_version": 1,
  "pack_version": "custom-test-1",
  "rules": [
    {
      "id": "custom-modbus",
      "enabled": true,
      "family": "ot_identity",
      "priority": 900,
      "confidence": 91,
      "match": { "protocols_contains": ["modbus_tcp"] },
      "set": { "asset_class": "custom_plc", "role": "custom_modbus_role" }
    }
  ]
}"#,
    )
    .unwrap();
    let custom_out = Command::new(&bin)
        .args([
            "replay",
            "--pcap",
            pcap_path.to_str().unwrap(),
            "--format",
            "json",
            "--rules",
            custom_rules.to_str().unwrap(),
        ])
        .output()
        .expect("run netprobe replay custom rules");
    assert!(custom_out.status.success());
    let custom_report: ReplayReport = serde_json::from_slice(&custom_out.stdout).unwrap();
    assert_eq!(custom_report.rule_pack_version, "custom-test-1");
    assert_eq!(
        hosts_by_key(&custom_report)["192.0.2.10"]
            .device_class
            .as_deref(),
        Some("custom_plc")
    );
}

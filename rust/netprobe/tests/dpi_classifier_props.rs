//! Hegel property-based tests for `serviceradar-netprobe` passive DPI
//! dissectors, top-level `DpiPipeline` dispatch, and `ClassifierEngine` fusion.
//!
//! All fixtures are strictly synthetic (RFC 5737 IPs, RFC 7042 MACs,
//! `example.com` domains, invented identifiers).

use std::net::{IpAddr, Ipv4Addr};
use std::sync::Arc;
use std::time::Duration;

use hegel::TestCase;
use hegel::generators as gs;
use prost::Message as _;
use serviceradar_netprobe::classifier::{
    AnchorKey, CaptureFlags, ClassifierEngine, DISAGREEMENT_CONFIDENCE_CAP, EvidenceFamily,
    HostSignals, MAX_EVIDENCE_SOURCES, MAX_OBSERVED_PROTOCOLS, ModelState, RulePack,
};
use serviceradar_netprobe::dpi::ot::{
    bacnet_ip::parse_bacnet_ip,
    cea852_lonworks::parse_cea852_lonworks,
    dnp3::{crc16_dnp, parse_dnp3},
    ethernet_ip_cip::{parse_cip_implicit_io, parse_ethernet_ip},
    iec104::parse_iec104,
    modbus_tcp::parse_modbus_tcp,
    opc_ua::parse_opc_ua,
    profinet_dcp::{parse_profinet_dcp_ethernet, parse_profinet_dcp_payload},
    s7comm::parse_s7comm,
};
use serviceradar_netprobe::dpi::{DpiPipeline, LinkType};
use serviceradar_netprobe::runtime_config::OtProtocolFlags;

const SRC_IP: [u8; 4] = [192, 0, 2, 10];
const DST_IP: [u8; 4] = [198, 51, 100, 20];
const SRC_MAC: [u8; 6] = [0x00, 0x00, 0x5e, 0x00, 0x53, 0x10];
const DST_MAC: [u8; 6] = [0x00, 0x00, 0x5e, 0x00, 0x53, 0x20];
const OT_PROTOS: &[&str] = &[
    "modbus_tcp",
    "ethernet_ip_cip",
    "bacnet_ip",
    "s7comm",
    "opc_ua",
    "dnp3",
    "iec104",
    "profinet_dcp",
    "cea852_lonworks",
];

fn all_ot_enabled() -> OtProtocolFlags {
    OtProtocolFlags {
        modbus_tcp: true,
        ethernet_ip_cip: true,
        bacnet_ip: true,
        s7comm: true,
        opc_ua: true,
        dnp3: true,
        iec104: true,
        profinet_dcp: true,
        cea852_lonworks: true,
    }
}

fn eth_ipv4(is_tcp: bool, vlan: bool, src_port: u16, dst_port: u16, payload: &[u8]) -> Vec<u8> {
    let l4_len = if is_tcp { 20 } else { 8 };
    let ip_len = (20 + l4_len + payload.len()).min(u16::MAX as usize) as u16;
    let mut p = Vec::with_capacity(18 + ip_len as usize);
    p.extend_from_slice(&DST_MAC);
    p.extend_from_slice(&SRC_MAC);
    if vlan {
        p.extend_from_slice(&[0x81, 0x00, 0x00, 0x64]);
    }
    p.extend_from_slice(&[0x08, 0x00, 0x45, 0x00]);
    p.extend_from_slice(&ip_len.to_be_bytes());
    p.extend_from_slice(&[0, 1, 0, 0, 64, if is_tcp { 6 } else { 17 }, 0, 0]);
    p.extend_from_slice(&SRC_IP);
    p.extend_from_slice(&DST_IP);
    p.extend_from_slice(&src_port.to_be_bytes());
    p.extend_from_slice(&dst_port.to_be_bytes());
    if is_tcp {
        p.extend_from_slice(&[0, 0, 0, 1, 0, 0, 0, 0, 0x50, 0x18, 4, 0, 0, 0, 0, 0]);
    } else {
        p.extend_from_slice(&((8 + payload.len()).min(u16::MAX as usize) as u16).to_be_bytes());
        p.extend_from_slice(&[0, 0]);
    }
    p.extend_from_slice(payload);
    p
}

fn modbus_mei(vendor: &[u8], model: &[u8]) -> Vec<u8> {
    let mut pdu = vec![0x2b, 0x0e, 0x01, 0x01, 0, 0, 3];
    for (id, val) in [
        (0u8, vendor),
        (3, b"https://hidden.example.com".as_slice()),
        (4, model),
    ] {
        pdu.extend_from_slice(&[id, val.len() as u8]);
        pdu.extend_from_slice(val);
    }
    let mut f = vec![0, 1, 0, 0];
    f.extend_from_slice(&((1 + pdu.len()) as u16).to_be_bytes());
    f.push(1);
    f.extend_from_slice(&pdu);
    f
}

fn dnp3_frame(control: u8, dst: u16, src: u16, user_data: &[u8]) -> Vec<u8> {
    let mut f = vec![0x05, 0x64, (5 + user_data.len()) as u8, control];
    f.extend_from_slice(&dst.to_le_bytes());
    f.extend_from_slice(&src.to_le_bytes());
    f.extend_from_slice(&crc16_dnp(&f).to_le_bytes());
    for chunk in user_data.chunks(16) {
        f.extend_from_slice(chunk);
        f.extend_from_slice(&crc16_dnp(chunk).to_le_bytes());
    }
    f
}

fn s7_plus(ver: u8) -> Vec<u8> {
    vec![0x03, 0, 0, 13, 2, 0xf0, 0x80, 0x72, ver, 0, 2, 0, 0]
}

fn bacnet_i_am(vendor_id: u16) -> Vec<u8> {
    let v = vendor_id.to_be_bytes();
    vec![
        0x81, 0x0a, 0, 21, 1, 0, 0x10, 0, 0xc4, 2, 0, 0, 1, 0x22, 5, 0xc4, 0x91, 3, 0x22, v[0],
        v[1],
    ]
}

fn enip_list_identity(vendor_id: u16, device_type: u16, serial: u32) -> Vec<u8> {
    let prod = b"ExamplePLC";
    let mut item = vec![1, 0];
    item.extend_from_slice(&[0u8; 16]);
    item.extend_from_slice(&vendor_id.to_le_bytes());
    item.extend_from_slice(&device_type.to_le_bytes());
    item.extend_from_slice(&[1, 0, 1, 2, 0, 0]);
    item.extend_from_slice(&serial.to_le_bytes());
    item.push(prod.len() as u8);
    item.extend_from_slice(prod);
    item.push(0);
    let mut body = vec![1, 0, 0x0c, 0];
    body.extend_from_slice(&(item.len() as u16).to_le_bytes());
    body.extend_from_slice(&item);
    let mut f = vec![0x63, 0];
    f.extend_from_slice(&(body.len() as u16).to_le_bytes());
    f.extend_from_slice(&[0u8; 20]);
    f.extend_from_slice(&body);
    f
}

fn opc_ua_hel() -> Vec<u8> {
    let url = b"opc.tcp://plc.example.com:4840/endpoint";
    let mut h = b"HELF\0\0\0\0".to_vec();
    h.extend_from_slice(&[0u8; 4]);
    for v in [65535u32, 65535, 0, 0, url.len() as u32] {
        h.extend_from_slice(&v.to_le_bytes());
    }
    h.extend_from_slice(url);
    let len = h.len() as u32;
    h[4..8].copy_from_slice(&len.to_le_bytes());
    h
}

fn profinet_eth(station: &[u8], vlan: bool) -> Vec<u8> {
    let mut blk = vec![2, 2, 0, station.len() as u8];
    blk.extend_from_slice(station);
    if station.len() & 1 == 1 {
        blk.push(0);
    }
    let mut eth = vec![0x01, 0x0e, 0xcf, 0, 0, 0];
    eth.extend_from_slice(&SRC_MAC);
    if vlan {
        eth.extend_from_slice(&[0x81, 0, 0, 0x64]);
    }
    eth.extend_from_slice(&[0x88, 0x92, 0xfe, 0xff, 5, 1, 0, 0, 0, 1, 0, 0]);
    eth.extend_from_slice(&(blk.len() as u16).to_be_bytes());
    eth.extend_from_slice(&blk);
    eth
}

fn cea852(version: u8, ptype: u8, ext_words: u8) -> Vec<u8> {
    let body: &[u8] = if ptype == 1 { &[0, 1, 2, 3] } else { &[] };
    let ext_len = usize::from(ext_words) * 4;
    let total = (20 + ext_len + body.len()) as u16;
    let mut p = total.to_be_bytes().to_vec();
    p.extend_from_slice(&[version, ptype, ext_words]);
    p.resize(20 + ext_len, 0);
    p.extend_from_slice(body);
    p
}

#[hegel::test]
fn ot_dissectors_never_panic_and_are_deterministic_on_arbitrary_bytes(tc: TestCase) {
    let payload = tc.draw(gs::binary().max_size(2560));
    let src_port = tc.draw(gs::integers::<u16>());
    let dst_port = tc.draw(gs::integers::<u16>());
    let allowed = vec!["eth1".to_owned()];

    assert_eq!(
        parse_modbus_tcp(&payload, src_port, dst_port),
        parse_modbus_tcp(&payload, src_port, dst_port)
    );
    assert_eq!(parse_s7comm(&payload), parse_s7comm(&payload));
    assert_eq!(parse_dnp3(&payload), parse_dnp3(&payload));
    assert_eq!(parse_bacnet_ip(&payload), parse_bacnet_ip(&payload));

    let enip = parse_ethernet_ip(&payload, false);
    assert_eq!(enip, parse_ethernet_ip(&payload, false));
    assert!(enip.is_none_or(|o| o.serial_number.is_none()));
    assert_eq!(
        parse_cip_implicit_io(&payload),
        parse_cip_implicit_io(&payload)
    );

    let opc = parse_opc_ua(&payload, false);
    assert_eq!(opc, parse_opc_ua(&payload, false));
    assert!(opc.is_none_or(|o| o.endpoint_url.is_none()));
    assert_eq!(parse_iec104(&payload), parse_iec104(&payload));

    let pndcp = parse_profinet_dcp_payload(&payload, SRC_MAC, false);
    assert_eq!(pndcp, parse_profinet_dcp_payload(&payload, SRC_MAC, false));
    assert!(pndcp.is_none_or(|o| o.name_of_station.is_none()));
    assert_eq!(
        parse_profinet_dcp_ethernet(&payload, "eth0", &allowed, true),
        None
    );
    let pndcp_eth = parse_profinet_dcp_ethernet(&payload, "eth1", &allowed, false);
    assert_eq!(
        pndcp_eth,
        parse_profinet_dcp_ethernet(&payload, "eth1", &allowed, false)
    );
    assert!(pndcp_eth.is_none_or(|o| o.name_of_station.is_none()));
    assert_eq!(
        parse_cea852_lonworks(&payload),
        parse_cea852_lonworks(&payload)
    );
}

#[hegel::test]
fn structured_ot_frames_privacy_mutation_and_truncation(tc: TestCase) {
    let vendor_id = tc.draw(gs::integers::<u16>());
    let serial = tc.draw(gs::integers::<u32>());
    let dev_type = tc.draw(gs::sampled_from(
        &[0x0002u16, 0x0007, 0x000c, 0x000e, 0x0018][..],
    ));
    let s7_ver = tc.draw(gs::integers::<u8>().min_value(1).max_value(3));
    let cea_ver = tc.draw(gs::integers::<u8>().min_value(1).max_value(2));
    let cea_type = tc.draw(gs::sampled_from(&[0x01u8, 0x02, 0x04, 0x09, 0x7f][..]));
    let ext_words = tc.draw(gs::integers::<u8>().max_value(4));
    let vlan = tc.draw(gs::booleans());
    let flip_byte = tc.draw(gs::integers::<u8>().min_value(1));
    let cut_pct = tc.draw(gs::integers::<usize>().max_value(100));
    let flip_pct = tc.draw(gs::integers::<usize>().max_value(99));

    let modbus = modbus_mei(b"ExampleCo", b"Unit-10");
    assert!(parse_modbus_tcp(&modbus, 502, 49152).is_some());
    assert!(parse_s7comm(&s7_plus(s7_ver)).is_some());
    assert!(parse_bacnet_ip(&bacnet_i_am(vendor_id)).is_some());
    assert!(parse_cea852_lonworks(&cea852(cea_ver, cea_type, ext_words)).is_some());
    assert!(parse_iec104(&[0x68, 4, 7, 0, 0, 0]).is_some());

    let enip = enip_list_identity(vendor_id, dev_type, serial);
    assert_eq!(parse_ethernet_ip(&enip, false).unwrap().serial_number, None);
    assert_eq!(
        parse_ethernet_ip(&enip, true).unwrap().serial_number,
        Some(serial)
    );

    let opc = opc_ua_hel();
    assert_eq!(parse_opc_ua(&opc, false).unwrap().endpoint_url, None);
    assert!(parse_opc_ua(&opc, true).unwrap().endpoint_url.is_some());

    let allowed = vec!["eth1".to_owned()];
    let pn = profinet_eth(b"station-01", vlan);
    assert_eq!(
        parse_profinet_dcp_ethernet(&pn, "eth1", &allowed, false)
            .unwrap()
            .name_of_station,
        None
    );
    assert_eq!(
        parse_profinet_dcp_ethernet(&pn, "eth1", &allowed, true)
            .unwrap()
            .name_of_station
            .as_deref(),
        Some("station-01")
    );

    for mut f in [modbus, enip, opc, pn] {
        let idx = (f.len() * flip_pct) / 100;
        if let Some(b) = f.get_mut(idx) {
            *b ^= flip_byte;
        }
        let trunc = &f[..(f.len() * cut_pct) / 100];
        let _ = parse_modbus_tcp(trunc, 502, 49152);
        let _ = parse_ethernet_ip(trunc, false);
        let _ = parse_opc_ua(trunc, false);
        let _ = parse_profinet_dcp_ethernet(trunc, "eth1", &allowed, false);
    }
}

#[hegel::test]
fn dnp3_header_and_crc_roundtrip(tc: TestCase) {
    let is_master = tc.draw(gs::booleans());
    let is_primary = tc.draw(gs::booleans());
    let fc = if is_primary {
        tc.draw(gs::sampled_from(
            &[0x00u8, 0x01, 0x02, 0x03, 0x04, 0x09][..],
        ))
    } else {
        tc.draw(gs::sampled_from(&[0x00u8, 0x01, 0x0b, 0x0e, 0x0f][..]))
    };
    let dst = tc.draw(gs::integers::<u16>());
    let src = tc.draw(gs::integers::<u16>());
    let user_data = tc.draw(gs::binary().max_size(48));
    let flip_idx = tc.draw(gs::integers::<usize>().max_value(9));
    let flip_bit = tc.draw(gs::integers::<u8>().max_value(7));

    let control = (u8::from(is_master) << 7) | (u8::from(is_primary) << 6) | fc;
    let mut frame = dnp3_frame(control, dst, src, &user_data);
    let obs = parse_dnp3(&frame).expect("valid DNP3 frame must parse");
    assert_eq!(
        (obs.is_master, obs.is_primary, obs.link_function_code),
        (is_master, is_primary, fc)
    );
    frame[flip_idx] ^= 1u8 << flip_bit;
    assert_eq!(parse_dnp3(&frame), None);
}

#[hegel::test]
fn top_level_dpi_dispatch_never_panics_and_respects_ot_opt_in(tc: TestCase) {
    const PORTS: &[u16] = &[
        80, 443, 502, 102, 4840, 20000, 2404, 44818, 2222, 47808, 1628, 1900, 631,
    ];
    let payload = tc.draw(gs::binary().max_size(512));
    let is_tcp = tc.draw(gs::booleans());
    let vlan = tc.draw(gs::booleans());
    let port = tc.draw(gs::sampled_from(PORTS));
    let (sp, dp) = if tc.draw(gs::booleans()) {
        (49152, port)
    } else {
        (port, 49152)
    };
    let pkt = eth_ipv4(is_tcp, vlan, sp, dp, &payload);

    let pipeline = DpiPipeline::phase2();
    let events = pipeline.analyze_packet("eth0", 1_000, LinkType::Ethernet, &pkt);
    assert!(events.len() <= 1);
    for event in &events {
        assert_eq!(event.source_ip, "192.0.2.10");
        assert_eq!(event.destination_ip, "198.51.100.20");
        assert_eq!(event.source_port, u32::from(sp));
        assert_eq!(event.destination_port, u32::from(dp));
        assert_eq!(event.transport_protocol, if is_tcp { "tcp" } else { "udp" });
        assert_eq!(event.interface_name, "eth0");
        assert_eq!(event.observed_at_unix_nano, 1_000);
        assert_ne!(event.protocol, "gnmi.candidate");
        if payload.first() != Some(&0x16) {
            assert_ne!(event.protocol, "tls");
        }
        if !is_tcp {
            assert_eq!(event.protocol, "quic");
        }
    }
    assert_eq!(
        DpiPipeline::observe_ot_classification_packet(
            &pkt,
            OtProtocolFlags::default(),
            CaptureFlags::default(),
        ),
        None
    );
    assert_eq!(
        DpiPipeline::observe_profinet_dcp_frame(
            &pkt,
            "eth1",
            &["eth1".to_owned()],
            OtProtocolFlags::default(),
            CaptureFlags::default(),
        ),
        None
    );
    if let Some((_, family, sig)) = DpiPipeline::observe_ot_classification_packet(
        &pkt,
        all_ot_enabled(),
        CaptureFlags::default(),
    ) {
        assert_eq!(family, EvidenceFamily::OtIdentity);
        let proto = sig.protocol.as_deref().expect("OT signal has protocol");
        assert!(OT_PROTOS.contains(&proto), "unexpected OT protocol {proto}");
    }
    if let Some((_, _, sig)) =
        DpiPipeline::observe_classification_packet(&pkt, CaptureFlags::default())
    {
        assert!(sig.protocol.as_deref().is_some_and(|p| !p.is_empty()));
    }
}

fn family_signal(slot: usize, model: Option<&str>) -> (EvidenceFamily, HostSignals) {
    let mut hint = ModelState::Unseen;
    if let Some(m) = model {
        hint.add(m);
    }
    let s = |p: &str| Some(p.to_owned());
    match slot {
        0 => (
            EvidenceFamily::OtIdentity,
            HostSignals {
                protocol: s("modbus_tcp"),
                ot_role: s("server"),
                ot_model_hint: hint,
                ..Default::default()
            },
        ),
        1 => (
            EvidenceFamily::Dhcp,
            HostSignals {
                protocol: s("dhcp"),
                dhcp_vendor_class: s("HP LaserJet Example"),
                dhcp_hostname: s("printer01.example.com"),
                ..Default::default()
            },
        ),
        2 => (
            EvidenceFamily::RtspOnvif,
            HostSignals {
                protocol: s("onvif"),
                onvif_types: vec!["NetworkVideoTransmitter".to_owned()],
                onvif_hardware: hint,
                ..Default::default()
            },
        ),
        3 => (
            EvidenceFamily::IppJetdirect,
            HostSignals {
                protocol: s("ipp"),
                ipp_model_hint: hint,
                ..Default::default()
            },
        ),
        4 => (
            EvidenceFamily::SipSdp,
            HostSignals {
                protocol: s("sip"),
                sip_banner: s("Yealink SIP-T54W"),
                ..Default::default()
            },
        ),
        5 => (
            EvidenceFamily::Ssdp,
            HostSignals {
                protocol: s("ssdp"),
                ssdp_target_type: s("urn:schemas-upnp-org:device:MediaRenderer:1"),
                ..Default::default()
            },
        ),
        6 => (
            EvidenceFamily::Nbns,
            HostSignals {
                protocol: s("nbns"),
                nbns_roles: vec!["domain_controller".to_owned()],
                ..Default::default()
            },
        ),
        7 => (
            EvidenceFamily::Mdns,
            HostSignals {
                protocol: s("mdns"),
                mdns_services: vec!["_ipp._tcp".to_owned()],
                mdns_model: model.map(str::to_owned),
                ..Default::default()
            },
        ),
        _ => (
            EvidenceFamily::L7Banner,
            HostSignals {
                protocol: s("ssh"),
                recog_product: s("OpenSSH"),
                ..Default::default()
            },
        ),
    }
}

#[hegel::test]
fn classifier_fusion_invariants_and_order_independence(tc: TestCase) {
    let pack = Arc::new(RulePack::bundled().expect("bundled rule pack loads"));
    let anchor = AnchorKey::Ip(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 55)));
    let raw_slots = tc.draw(
        gs::vecs(gs::integers::<usize>().max_value(8))
            .min_size(1)
            .max_size(9),
    );
    let mut slots = Vec::new();
    for s in raw_slots {
        if !slots.contains(&s) {
            slots.push(s);
        }
    }
    let perm = tc.draw(gs::permutations(slots.as_slice()));
    let conflict = tc.draw(gs::booleans());

    let new_engine = || {
        ClassifierEngine::new(
            Arc::clone(&pack),
            64,
            Duration::from_secs(300),
            CaptureFlags::default(),
        )
    };
    let (mut e1, mut e2) = (new_engine(), new_engine());

    let model_slots: Vec<usize> = slots
        .iter()
        .copied()
        .filter(|s| matches!(s, 0 | 2 | 3 | 7))
        .collect();
    let model_for = |s: usize| {
        if conflict && model_slots.len() >= 2 && model_slots[0] == s {
            Some("Model-Alpha")
        } else if conflict && model_slots.len() >= 2 && model_slots[1] == s {
            Some("Model-Beta")
        } else {
            None
        }
    };
    let (mut o1, mut o2) = (None, None);
    for (i, &s) in slots.iter().enumerate() {
        let (f, sig) = family_signal(s, model_for(s));
        o1 = e1.observe(1, anchor, f, sig, 10_000 + i as i64);
    }
    for (i, &s) in perm.iter().enumerate() {
        let (f, sig) = family_signal(s, model_for(s));
        o2 = e2.observe(1, anchor, f, sig, 10_000 + i as i64);
    }

    let (a, b) = (o1.expect("matches rule"), o2.expect("permuted matches"));
    assert!(a.confidence <= 100);
    let distinct_classes: std::collections::BTreeSet<&str> = slots
        .iter()
        .map(|s| match s {
            0 => "plc",
            1 | 3 | 7 => "printer",
            2 => "ip_camera",
            4 => "voip_phone",
            5 => "media_device",
            _ => "server",
        })
        .collect();
    assert_eq!(a.disagreement, distinct_classes.len() >= 2);
    assert!(!a.disagreement || a.confidence <= DISAGREEMENT_CONFIDENCE_CAP);
    assert!(a.evidence_sources.len() <= MAX_EVIDENCE_SOURCES);
    assert!(a.observed_protocols.len() <= MAX_OBSERVED_PROTOCOLS);
    assert_eq!((a.captured_hostname, a.captured_vendor_class), (None, None));
    if conflict && model_slots.len() >= 2 {
        assert_eq!(a.model, None);
    }
    assert_eq!(
        (
            &a.asset_class,
            &a.vendor_name,
            &a.model,
            a.confidence,
            a.disagreement,
            a.purdue_level,
            &a.matched_rule_ids
        ),
        (
            &b.asset_class,
            &b.vendor_name,
            &b.model,
            b.confidence,
            b.disagreement,
            b.purdue_level,
            &b.matched_rule_ids
        )
    );

    let (rf, rsig) = family_signal(slots[0], None);
    let rep = e1
        .observe(1, anchor, rf, rsig, 20_000)
        .expect("repeat classifies");
    assert_eq!(
        (rep.confidence, rep.disagreement),
        (a.confidence, a.disagreement)
    );
}

fn synthetic_tls_client_hello(sni: Option<&[u8]>, alpns: &[&[u8]]) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(&0x0303u16.to_be_bytes());
    body.extend_from_slice(&[0x42u8; 32]);
    body.push(0);
    body.extend_from_slice(&2u16.to_be_bytes());
    body.extend_from_slice(&0x1301u16.to_be_bytes());
    body.push(1);
    body.push(0);

    let mut extensions = Vec::new();
    if let Some(host) = sni {
        let mut ext = Vec::new();
        ext.extend_from_slice(&((host.len() + 3) as u16).to_be_bytes());
        ext.push(0);
        ext.extend_from_slice(&(host.len() as u16).to_be_bytes());
        ext.extend_from_slice(host);
        extensions.extend_from_slice(&0x0000u16.to_be_bytes());
        extensions.extend_from_slice(&(ext.len() as u16).to_be_bytes());
        extensions.extend_from_slice(&ext);
    }
    if !alpns.is_empty() {
        let mut list = Vec::new();
        for proto in alpns {
            list.push(proto.len() as u8);
            list.extend_from_slice(proto);
        }
        let mut ext = Vec::with_capacity(2 + list.len());
        ext.extend_from_slice(&(list.len() as u16).to_be_bytes());
        ext.extend_from_slice(&list);
        extensions.extend_from_slice(&0x0010u16.to_be_bytes());
        extensions.extend_from_slice(&(ext.len() as u16).to_be_bytes());
        extensions.extend_from_slice(&ext);
    }
    body.extend_from_slice(&(extensions.len() as u16).to_be_bytes());
    body.extend_from_slice(&extensions);

    let len = body.len() as u32;
    let mut handshake = vec![
        0x01,
        ((len >> 16) & 0xff) as u8,
        ((len >> 8) & 0xff) as u8,
        (len & 0xff) as u8,
    ];
    handshake.extend_from_slice(&body);

    let mut record = vec![0x16, 0x03, 0x03];
    record.extend_from_slice(&(handshake.len() as u16).to_be_bytes());
    record.extend_from_slice(&handshake);
    record
}

#[hegel::test]
fn gnmi_candidate_dpi_invariants_and_sni_privacy(tc: TestCase) {
    let pipeline = DpiPipeline::phase2();
    let is_tcp = tc.draw(gs::booleans());
    let vlan = tc.draw(gs::booleans());
    let reverse = tc.draw(gs::booleans());
    let port = tc.draw(gs::sampled_from(
        &[6030u16, 9339, 57400, 50051, 443, 8443, 8080][..],
    ));
    let has_h2 = tc.draw(gs::booleans());
    let prepend_http1 = tc.draw(gs::booleans());
    let with_sni = tc.draw(gs::booleans());
    let non_hello_is_tls_record = tc.draw(gs::booleans());
    let raw_lead = tc.draw(gs::integers::<u8>().max_value(254));
    let tail = tc.draw(gs::binary().max_size(512));

    let (src_port, dst_port) = if reverse {
        (port, 443)
    } else {
        (49152, port)
    };

    let mut non_hello_payload = Vec::with_capacity(6 + tail.len());
    if non_hello_is_tls_record {
        let hs_type = if raw_lead >= 0x01 {
            raw_lead + 1
        } else {
            raw_lead
        };
        let record_len = (4 + tail.len()).min(u16::MAX as usize) as u16;
        non_hello_payload.extend_from_slice(&[0x16, 0x03, 0x03]);
        non_hello_payload.extend_from_slice(&record_len.to_be_bytes());
        non_hello_payload.push(hs_type);
    } else {
        let record_type = if raw_lead >= 0x16 {
            raw_lead + 1
        } else {
            raw_lead
        };
        non_hello_payload.push(record_type);
    }
    non_hello_payload.extend_from_slice(&tail);

    let non_hello_pkt = eth_ipv4(true, vlan, 49152, port, &non_hello_payload);
    let non_hello_events =
        pipeline.analyze_packet("eth0", 1_000, LinkType::Ethernet, &non_hello_pkt);
    assert!(non_hello_events.len() <= 1);
    assert!(
        non_hello_events
            .iter()
            .all(|e| e.protocol != "gnmi.candidate")
    );
    if !non_hello_is_tls_record {
        assert!(non_hello_events.iter().all(|e| e.protocol != "tls"));
    }

    let mut alpns: Vec<&[u8]> = Vec::new();
    if prepend_http1 {
        alpns.push(b"http/1.1");
    }
    if has_h2 {
        alpns.push(b"h2");
    } else if !prepend_http1 {
        alpns.push(b"grpc-exp");
    }
    let sni = with_sni.then_some(b"spine-secret.example.com".as_slice());
    let hello = synthetic_tls_client_hello(sni, &alpns);
    let pkt = eth_ipv4(is_tcp, vlan, src_port, dst_port, &hello);
    let events = pipeline.analyze_packet("eth0", 4_321, LinkType::Ethernet, &pkt);

    let is_gnmi_dst = matches!(dst_port, 6030 | 9339 | 57400 | 50051);
    if is_tcp && is_gnmi_dst && has_h2 {
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].protocol, "gnmi.candidate");
        assert_eq!(events[0].dissector_id, "gnmi_tls_alpn_h2");
        assert!((events[0].confidence - 0.97).abs() < 1e-6);
    } else if is_tcp {
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].protocol, "tls");
        assert_eq!(events[0].dissector_id, "tls_sni");
    } else {
        assert!(events.iter().all(|e| e.protocol != "gnmi.candidate"));
    }

    for event in &events {
        let encoded = event.encode_to_vec();
        assert!(
            !encoded
                .windows(b"spine-secret".len())
                .any(|w| w == b"spine-secret")
        );
    }
}

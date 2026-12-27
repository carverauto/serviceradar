//! Criterion benchmarks for `serviceradar-netprobe` OT/IT DPI dissectors,
//! top-level `DpiPipeline` dispatch, and `ClassifierEngine` rule evaluation.
//!
//! All fixtures are strictly synthetic (RFC 5737 IPs, RFC 7042 MACs,
//! `example.com` domains, invented identifiers).

use std::hint::black_box;
use std::net::{IpAddr, Ipv4Addr};
use std::sync::Arc;
use std::time::Duration;

use criterion::{Criterion, criterion_group, criterion_main};
use serviceradar_netprobe::classifier::{
    AnchorKey, CaptureFlags, ClassifierEngine, EvidenceFamily, HostSignals, ModelState, RulePack,
};
use serviceradar_netprobe::dpi::ot::{
    bacnet_ip::parse_bacnet_ip,
    cea852_lonworks::parse_cea852_lonworks,
    dnp3::{crc16_dnp, parse_dnp3},
    ethernet_ip_cip::{parse_cip_implicit_io, parse_ethernet_ip},
    iec104::parse_iec104,
    modbus_tcp::parse_modbus_tcp,
    opc_ua::parse_opc_ua,
    profinet_dcp::parse_profinet_dcp_ethernet,
    s7comm::parse_s7comm,
};
use serviceradar_netprobe::dpi::{DpiPipeline, LinkType};
use serviceradar_netprobe::runtime_config::OtProtocolFlags;

const SRC_MAC: [u8; 6] = [0x00, 0x00, 0x5e, 0x00, 0x53, 0x10];
const DST_MAC: [u8; 6] = [0x00, 0x00, 0x5e, 0x00, 0x53, 0x20];
const SRC_IP: [u8; 4] = [192, 0, 2, 10];
const DST_IP: [u8; 4] = [198, 51, 100, 20];

fn all_ot_flags() -> OtProtocolFlags {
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

fn wrap_eth_ipv4(is_tcp: bool, src_port: u16, dst_port: u16, payload: &[u8]) -> Vec<u8> {
    let l4_len = if is_tcp { 20 } else { 8 };
    let ip_len = (20 + l4_len + payload.len()) as u16;
    let mut pkt = Vec::with_capacity(14 + ip_len as usize);
    pkt.extend_from_slice(&DST_MAC);
    pkt.extend_from_slice(&SRC_MAC);
    pkt.extend_from_slice(&0x0800u16.to_be_bytes());
    pkt.extend_from_slice(&[0x45, 0x00]);
    pkt.extend_from_slice(&ip_len.to_be_bytes());
    pkt.extend_from_slice(&[0x00, 0x01, 0x00, 0x00, 64, if is_tcp { 6 } else { 17 }]);
    pkt.extend_from_slice(&[0x00, 0x00]);
    pkt.extend_from_slice(&SRC_IP);
    pkt.extend_from_slice(&DST_IP);
    pkt.extend_from_slice(&src_port.to_be_bytes());
    pkt.extend_from_slice(&dst_port.to_be_bytes());
    if is_tcp {
        pkt.extend_from_slice(&1u32.to_be_bytes());
        pkt.extend_from_slice(&0u32.to_be_bytes());
        pkt.extend_from_slice(&[0x50, 0x18, 0x04, 0x00, 0, 0, 0, 0]);
    } else {
        pkt.extend_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
        pkt.extend_from_slice(&[0, 0]);
    }
    pkt.extend_from_slice(payload);
    pkt
}

fn modbus_mei_frame() -> Vec<u8> {
    let mut pdu = vec![0x2b, 0x0e, 0x01, 0x01, 0x00, 0x00, 0x03];
    for (id, val) in [
        (0x00u8, b"ExampleAuto".as_slice()),
        (0x01u8, b"PLC-9000".as_slice()),
        (0x02u8, b"4.2.1".as_slice()),
    ] {
        pdu.push(id);
        pdu.push(val.len() as u8);
        pdu.extend_from_slice(val);
    }
    let mut frame = vec![0x00, 0x01, 0x00, 0x00];
    frame.extend_from_slice(&((1 + pdu.len()) as u16).to_be_bytes());
    frame.push(0x01);
    frame.extend_from_slice(&pdu);
    frame
}

fn s7comm_szl_frame() -> Vec<u8> {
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

    let mut pkt = vec![0x03, 0x00];
    pkt.extend_from_slice(&((4 + 3 + s7.len()) as u16).to_be_bytes());
    pkt.extend_from_slice(&[0x02, 0xf0, 0x80]);
    pkt.extend_from_slice(&s7);
    pkt
}

fn dnp3_frame() -> Vec<u8> {
    let user = [0xc0, 0xc0, 0x01, 0x3c, 0x02, 0x06];
    let mut frame = vec![
        0x05,
        0x64,
        (5 + user.len()) as u8,
        0xc4,
        0x01,
        0x00,
        0x02,
        0x00,
    ];
    frame.extend_from_slice(&crc16_dnp(&frame).to_le_bytes());
    frame.extend_from_slice(&user);
    frame.extend_from_slice(&crc16_dnp(&user).to_le_bytes());
    frame
}

fn bacnet_i_am_frame() -> Vec<u8> {
    vec![
        0x81, 0x0a, 0x00, 0x15, 0x01, 0x00, 0x10, 0x00, 0xc4, 0x02, 0x00, 0x00, 0x64, 0x22, 0x05,
        0xc4, 0x91, 0x03, 0x22, 0x03, 0xe7,
    ]
}

fn enip_list_identity_frame() -> Vec<u8> {
    let product = b"ExamplePLC-1756";
    let mut item = Vec::new();
    item.extend_from_slice(&1u16.to_le_bytes());
    item.extend_from_slice(&[0u8; 16]);
    item.extend_from_slice(&0x0001u16.to_le_bytes());
    item.extend_from_slice(&0x000eu16.to_le_bytes());
    item.extend_from_slice(&0x0042u16.to_le_bytes());
    item.extend_from_slice(&[21, 11, 0x60, 0x00]);
    item.extend_from_slice(&0x1234_5678u32.to_le_bytes());
    item.push(product.len() as u8);
    item.extend_from_slice(product);
    item.push(0);

    let mut body = vec![0x01, 0x00, 0x0c, 0x00];
    body.extend_from_slice(&(item.len() as u16).to_le_bytes());
    body.extend_from_slice(&item);

    let mut frame = vec![0x63, 0x00];
    frame.extend_from_slice(&(body.len() as u16).to_le_bytes());
    frame.extend_from_slice(&[0u8; 20]);
    frame.extend_from_slice(&body);
    frame
}

fn cip_implicit_frame() -> Vec<u8> {
    vec![
        0x02, 0x00, 0x02, 0x80, 0x08, 0x00, 0x01, 0x02, 0x03, 0x04, 0, 0, 0, 1, 0xb1, 0x00, 0x04,
        0x00, 0x00, 0x01, 0xaa, 0x55,
    ]
}

fn opc_ua_get_endpoints_frame() -> Vec<u8> {
    let push_str = |buf: &mut Vec<u8>, s: &str| {
        buf.extend_from_slice(&(s.len() as u32).to_le_bytes());
        buf.extend_from_slice(s.as_bytes());
    };
    let mut body = vec![0x01, 0x00, 0xaf, 0x01];
    body.extend_from_slice(&[0u8; 24]);
    body.extend_from_slice(&1u32.to_le_bytes());
    push_str(&mut body, "opc.tcp://192.0.2.50:4840/private");
    push_str(&mut body, "urn:example:server");
    push_str(&mut body, "https://opc.example.com/product");
    body.push(0x02);
    push_str(&mut body, "ExampleControls");
    body.extend_from_slice(&0u32.to_le_bytes());

    let mut msg = vec![b'M', b'S', b'G', b'F'];
    msg.extend_from_slice(&((24 + body.len()) as u32).to_le_bytes());
    msg.extend_from_slice(&[0u8; 16]);
    msg.extend_from_slice(&body);
    msg
}

fn profinet_eth_frame() -> Vec<u8> {
    let blocks = [
        0x02, 0x01, 0x00, 0x0c, b'E', b'x', b'a', b'm', b'p', b'l', b'e', b'I', b'O', b'2', b'0',
        b'0', 0x02, 0x03, 0x00, 0x04, 0x00, 0x2a, 0x01, 0x05, 0x02, 0x04, 0x00, 0x04, 0x00, 0x00,
        0x01, 0x00,
    ];
    let mut eth = vec![0x01, 0x0e, 0xcf, 0x00, 0x00, 0x00];
    eth.extend_from_slice(&SRC_MAC);
    eth.extend_from_slice(&0x8892u16.to_be_bytes());
    eth.extend_from_slice(&[0xfe, 0xff, 0x05, 0x01, 0, 0, 0, 1, 0, 0]);
    eth.extend_from_slice(&(blocks.len() as u16).to_be_bytes());
    eth.extend_from_slice(&blocks);
    eth
}

fn cea852_frame() -> Vec<u8> {
    let mut pkt = vec![0x00, 0x18, 0x01, 0x01, 0x00];
    pkt.extend_from_slice(&[0u8; 15]);
    pkt.extend_from_slice(&[0x00, 0x01, 0x02, 0x03]);
    pkt
}

fn dhcpv4_discover_payload() -> Vec<u8> {
    let mut p = vec![0u8; 240];
    p[0] = 1;
    p[1] = 1;
    p[2] = 6;
    p[28..34].copy_from_slice(&SRC_MAC);
    p[236..240].copy_from_slice(&[99, 130, 83, 99]);
    p.extend_from_slice(&[53, 1, 1, 55, 4, 1, 3, 6, 15, 60, 11]);
    p.extend_from_slice(b"HP LaserJet");
    p.push(255);
    p
}

fn bench_ot_dissectors(c: &mut Criterion) {
    let modbus = modbus_mei_frame();
    let s7 = s7comm_szl_frame();
    let dnp3 = dnp3_frame();
    let bacnet = bacnet_i_am_frame();
    let enip = enip_list_identity_frame();
    let cip_io = cip_implicit_frame();
    let opc = opc_ua_get_endpoints_frame();
    let iec104 = [
        0x68, 0x0e, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
        0x00,
    ];
    let profinet = profinet_eth_frame();
    let cea852 = cea852_frame();
    let allowed = vec!["eth1".to_owned()];

    let mut group = c.benchmark_group("ot_dissectors");
    group.bench_function("modbus_tcp_mei", |b| {
        b.iter(|| parse_modbus_tcp(black_box(&modbus), 502, 49152))
    });
    group.bench_function("s7comm_szl", |b| b.iter(|| parse_s7comm(black_box(&s7))));
    group.bench_function("dnp3_frame", |b| b.iter(|| parse_dnp3(black_box(&dnp3))));
    group.bench_function("bacnet_i_am", |b| {
        b.iter(|| parse_bacnet_ip(black_box(&bacnet)))
    });
    group.bench_function("ethernet_ip_list_identity", |b| {
        b.iter(|| parse_ethernet_ip(black_box(&enip), false))
    });
    group.bench_function("cip_implicit_io", |b| {
        b.iter(|| parse_cip_implicit_io(black_box(&cip_io)))
    });
    group.bench_function("opc_ua_get_endpoints", |b| {
        b.iter(|| parse_opc_ua(black_box(&opc), false))
    });
    group.bench_function("iec104_i_frame", |b| {
        b.iter(|| parse_iec104(black_box(&iec104)))
    });
    group.bench_function("profinet_dcp_eth", |b| {
        b.iter(|| parse_profinet_dcp_ethernet(black_box(&profinet), "eth1", &allowed, false))
    });
    group.bench_function("cea852_lonworks_data", |b| {
        b.iter(|| parse_cea852_lonworks(black_box(&cea852)))
    });
    group.finish();
}

fn bench_it_and_pipeline(c: &mut Criterion) {
    let pipeline = DpiPipeline::phase2();
    let http_pkt = wrap_eth_ipv4(
        true,
        49152,
        80,
        b"GET /status HTTP/1.1\r\nHost: host01.example.com\r\n\r\n",
    );
    let dhcp_pkt = wrap_eth_ipv4(false, 68, 67, &dhcpv4_discover_payload());
    let ssdp_pkt = wrap_eth_ipv4(
        false,
        1900,
        1900,
        b"NOTIFY * HTTP/1.1\r\nNT: urn:schemas-upnp-org:device:MediaRenderer:1\r\nSERVER: ExampleOS/1.0\r\n\r\n",
    );
    let modbus_pkt = wrap_eth_ipv4(true, 502, 49152, &modbus_mei_frame());
    let profinet_pkt = profinet_eth_frame();
    let ot_flags = all_ot_flags();
    let allowed = vec!["eth1".to_owned()];

    let mut group = c.benchmark_group("dpi_pipeline");
    group.bench_function("phase2_http1", |b| {
        b.iter(|| pipeline.analyze_packet("eth0", 1_000, LinkType::Ethernet, black_box(&http_pkt)))
    });
    group.bench_function("observe_dhcpv4_discover", |b| {
        b.iter(|| {
            DpiPipeline::observe_classification_packet(
                black_box(&dhcp_pkt),
                CaptureFlags::default(),
            )
        })
    });
    group.bench_function("observe_ssdp_notify", |b| {
        b.iter(|| {
            DpiPipeline::observe_classification_packet(
                black_box(&ssdp_pkt),
                CaptureFlags::default(),
            )
        })
    });
    group.bench_function("observe_ot_modbus_packet", |b| {
        b.iter(|| {
            DpiPipeline::observe_ot_classification_packet(
                black_box(&modbus_pkt),
                ot_flags,
                CaptureFlags::default(),
            )
        })
    });
    group.bench_function("observe_profinet_dcp_packet", |b| {
        b.iter(|| {
            DpiPipeline::observe_profinet_dcp_frame(
                black_box(&profinet_pkt),
                "eth1",
                &allowed,
                ot_flags,
                CaptureFlags::default(),
            )
        })
    });
    group.finish();
}

fn bench_classifier(c: &mut Criterion) {
    let pack = Arc::new(RulePack::bundled().expect("bundled rule pack loads"));
    let anchor = AnchorKey::Ip(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 55)));
    let ot_signal = HostSignals {
        protocol: Some("modbus_tcp".to_owned()),
        ot_role: Some("server".to_owned()),
        ot_model_hint: ModelState::Unique("PLC-9000".to_owned()),
        ..Default::default()
    };
    let dhcp_signal = HostSignals {
        protocol: Some("dhcp".to_owned()),
        dhcp_vendor_class: Some("HP LaserJet Example".to_owned()),
        ..Default::default()
    };
    let ssdp_signal = HostSignals {
        protocol: Some("ssdp".to_owned()),
        ssdp_target_type: Some("urn:schemas-upnp-org:device:MediaRenderer:1".to_owned()),
        ..Default::default()
    };

    let mut group = c.benchmark_group("classifier");
    group.bench_function("observe_single_ot_signal", |b| {
        let mut engine = ClassifierEngine::new(
            Arc::clone(&pack),
            256,
            Duration::from_secs(300),
            CaptureFlags::default(),
        );
        b.iter(|| {
            black_box(engine.observe(
                1,
                anchor,
                EvidenceFamily::OtIdentity,
                ot_signal.clone(),
                1_000,
            ))
        })
    });
    group.bench_function("classify_multi_family_fusion", |b| {
        let mut engine = ClassifierEngine::new(
            Arc::clone(&pack),
            256,
            Duration::from_secs(300),
            CaptureFlags::default(),
        );
        engine.observe(
            1,
            anchor,
            EvidenceFamily::OtIdentity,
            ot_signal.clone(),
            1_000,
        );
        engine.observe(1, anchor, EvidenceFamily::Dhcp, dhcp_signal.clone(), 1_001);
        engine.observe(1, anchor, EvidenceFamily::Ssdp, ssdp_signal.clone(), 1_002);
        b.iter(|| black_box(engine.classify(1, anchor)))
    });
    group.finish();
}

criterion_group!(
    name = benches;
    config = Criterion::default()
        .sample_size(20)
        .warm_up_time(Duration::from_millis(100))
        .measurement_time(Duration::from_millis(300))
        .without_plots()
        .configure_from_args();
    targets = bench_ot_dissectors, bench_it_and_pipeline, bench_classifier
);
criterion_main!(benches);

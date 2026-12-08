//! Live end-to-end validation of `serviceradar-bmp-collector` against a real
//! JetStream `nats-server`, driven over TCP with synthetic RFC 7854 / RFC 4271
//! BMP/BGP wire frames.
//!
//! All addresses, ASNs, prefixes, and identifiers are synthetic (RFC 5737
//! documentation space `192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`,
//! RFC 6996 private ASNs).

use async_nats::jetstream::{
    self,
    stream::{DiscardPolicy, RetentionPolicy, StorageType},
};
use serde_json::Value;
use std::collections::HashMap;
use std::fs::{self, File};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

struct Proc(Child);

impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct TempDir(PathBuf);

impl TempDir {
    fn new(label: &str) -> Self {
        let base = std::env::var_os("TEST_TMPDIR")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let dir = base.join(format!("bmp-live-e2e-{label}-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).expect("create temp test directory");
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .expect("bind ephemeral port")
        .local_addr()
        .expect("read ephemeral port")
        .port()
}

fn bmp_collector_bin() -> String {
    std::env::var("BMP_COLLECTOR_BIN")
        .ok()
        .or_else(|| option_env!("CARGO_BIN_EXE_serviceradar-bmp-collector").map(str::to_string))
        .expect("BMP_COLLECTOR_BIN (or CARGO_BIN_EXE_serviceradar-bmp-collector) must be set")
}

fn nats_server_bin() -> String {
    std::env::var("NATS_SERVER_BIN").unwrap_or_else(|_| "nats-server".to_string())
}

async fn start_nats(root: &Path) -> (Proc, String, jetstream::Context) {
    let port = free_port();
    let store_dir = root.join("js");
    fs::create_dir_all(&store_dir).expect("create jetstream store dir");

    let proc = Proc(
        Command::new(nats_server_bin())
            .args(["-a", "127.0.0.1", "-p", &port.to_string(), "-js", "-sd"])
            .arg(&store_dir)
            .stdout(File::create(root.join("nats.out")).expect("nats.out"))
            .stderr(File::create(root.join("nats.err")).expect("nats.err"))
            .spawn()
            .expect("spawn real nats-server"),
    );

    let url = format!("nats://127.0.0.1:{port}");
    let deadline = Instant::now() + Duration::from_secs(15);
    let client = loop {
        if let Ok(client) = async_nats::connect(&url).await {
            break client;
        }
        assert!(
            Instant::now() < deadline,
            "nats-server did not accept connections at {url}"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };

    (proc, url, jetstream::new(client))
}

fn write_collector_config(
    root: &Path,
    nats_url: &str,
    bmp_port: u16,
    metrics_port: u16,
    heartbeat_secs: u64,
) -> PathBuf {
    let config_path = root.join("bmp-collector.json");
    let config = serde_json::json!({
        "listen_addr": format!("127.0.0.1:{bmp_port}"),
        "metrics_addr": format!("127.0.0.1:{metrics_port}"),
        "nats_url": nats_url,
        "nats_tls_required": false,
        "stream_name": "ARANCINI_CAUSAL",
        "stream_replicas": 1,
        "stream_max_bytes": 67_108_864,
        "router_heartbeat_interval_secs": heartbeat_secs,
        "read_timeout_secs": 10
    });
    fs::write(
        &config_path,
        serde_json::to_vec_pretty(&config).expect("serialize collector config"),
    )
    .expect("write collector config");
    config_path
}

fn spawn_collector(root: &Path, config_path: &Path, tag: &str) -> Proc {
    Proc(
        Command::new(bmp_collector_bin())
            .arg("--config")
            .arg(config_path)
            .env("RUST_LOG", "info")
            .stdout(File::create(root.join(format!("collector-{tag}.out"))).expect("collector out"))
            .stderr(File::create(root.join(format!("collector-{tag}.err"))).expect("collector err"))
            .spawn()
            .expect("spawn serviceradar-bmp-collector"),
    )
}

async fn wait_for_stream_reconciled(
    js: &jetstream::Context,
    stream_name: &str,
    expected_subjects: &[&str],
) -> jetstream::stream::Config {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        if let Ok(mut stream) = js.get_stream(stream_name).await
            && let Ok(info) = stream.info().await
        {
            let owner_matches = info
                .config
                .metadata
                .get("serviceradar.owner")
                .map(String::as_str)
                == Some("bmp-collector");
            let has_all_subjects = expected_subjects
                .iter()
                .all(|subject| info.config.subjects.iter().any(|s| s == subject));
            if owner_matches && has_all_subjects {
                return info.config.clone();
            }
        }
        assert!(
            Instant::now() < deadline,
            "stream {stream_name} was not created/reconciled with {expected_subjects:?} within 15s"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn connect_bmp_listener(port: u16) -> TcpStream {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        match TcpStream::connect(("127.0.0.1", port)).await {
            Ok(stream) => return stream,
            Err(_) if Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(err) => panic!("failed connecting to bmp-collector on 127.0.0.1:{port}: {err}"),
        }
    }
}

#[derive(Debug, Clone)]
struct StreamRecord {
    seq: u64,
    subject: String,
    payload: Value,
}

async fn read_records_since(js: &jetstream::Context, start_seq: u64) -> Vec<StreamRecord> {
    let mut stream = js
        .get_stream("ARANCINI_CAUSAL")
        .await
        .expect("get ARANCINI_CAUSAL stream");
    let info = stream.info().await.expect("read stream info");
    let last_seq = info.state.last_sequence;
    let mut records = Vec::new();
    for seq in start_seq..=last_seq {
        if let Ok(raw) = stream.get_raw_message(seq).await {
            let payload: Value =
                serde_json::from_slice(&raw.payload).expect("valid JSON payload in JetStream");
            records.push(StreamRecord {
                seq: raw.sequence,
                subject: raw.subject.to_string(),
                payload,
            });
        }
    }
    records
}

async fn wait_until_records<F>(
    js: &jetstream::Context,
    start_seq: u64,
    timeout_dur: Duration,
    what: &str,
    predicate: F,
) -> Vec<StreamRecord>
where
    F: Fn(&[StreamRecord]) -> bool,
{
    let deadline = Instant::now() + timeout_dur;
    loop {
        let records = read_records_since(js, start_seq).await;
        if predicate(&records) {
            return records;
        }
        if Instant::now() >= deadline {
            panic!(
                "timed out waiting for {what} (from seq {start_seq}); observed records: {records:#?}"
            );
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn bmp_frame(msg_type: u8, body: &[u8]) -> Vec<u8> {
    let mut frame = vec![3];
    let length = (6 + body.len()) as u32;
    frame.extend_from_slice(&length.to_be_bytes());
    frame.push(msg_type);
    frame.extend_from_slice(body);
    frame
}

fn initiation_frame() -> Vec<u8> {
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

fn termination_frame() -> Vec<u8> {
    bmp_frame(5, &[])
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

fn bgp_open_bytes(header_asn: u16, four_byte_asn: Option<u32>, bgp_id: [u8; 4]) -> Vec<u8> {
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

fn peer_up_frame(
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

fn peer_down_frame(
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

fn as_path_attr(asns: &[u32]) -> Vec<u8> {
    let mut value = vec![2, asns.len() as u8];
    for asn in asns {
        value.extend_from_slice(&asn.to_be_bytes());
    }
    let mut attr = vec![0x40, 2, value.len() as u8];
    attr.extend_from_slice(&value);
    attr
}

fn route_frame(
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn live_stream_reconciliation_and_fresh_creation_bind_peer_and_router_subjects() {
    let dir = TempDir::new("stream-reconcile");
    let (_nats, nats_url, js) = start_nats(dir.path()).await;

    // 1. Fresh creation: ARANCINI_CAUSAL does not exist yet.
    let bmp_port_1 = free_port();
    let metrics_port_1 = free_port();
    let cfg_1 = write_collector_config(dir.path(), &nats_url, bmp_port_1, metrics_port_1, 30);
    let collector_1 = spawn_collector(dir.path(), &cfg_1, "fresh");

    let created = wait_for_stream_reconciled(
        &js,
        "ARANCINI_CAUSAL",
        &[
            "arancini.peers.>",
            "arancini.routers.>",
            "arancini.updates.>",
        ],
    )
    .await;
    assert_eq!(created.discard, DiscardPolicy::New);
    assert_eq!(created.max_age, Duration::from_secs(24 * 60 * 60));
    println!(
        "EVIDENCE[stream-fresh]: name={} owner={:?} subjects={:?} max_bytes={} discard={:?} max_age_secs={}",
        created.name,
        created.metadata.get("serviceradar.owner"),
        created.subjects,
        created.max_bytes,
        created.discard,
        created.max_age.as_secs()
    );
    drop(collector_1);

    // 2. Legacy stream reconciliation: pre-existing ARANCINI_CAUSAL owned by event-writer
    //    with only arancini.updates.> and an operator custom subject.
    js.delete_stream("ARANCINI_CAUSAL")
        .await
        .expect("delete fresh stream before legacy test");
    js.create_stream(jetstream::stream::Config {
        name: "ARANCINI_CAUSAL".to_string(),
        subjects: vec![
            "arancini.updates.>".to_string(),
            "bgp.causal.extra.>".to_string(),
        ],
        storage: StorageType::File,
        retention: RetentionPolicy::Limits,
        discard: DiscardPolicy::New,
        max_bytes: 128 * 1024 * 1024,
        max_age: Duration::from_secs(48 * 60 * 60),
        num_replicas: 1,
        metadata: HashMap::from([
            ("serviceradar.owner".to_string(), "event-writer".to_string()),
            ("example.note".to_string(), "kept".to_string()),
        ]),
        ..Default::default()
    })
    .await
    .expect("seed legacy ARANCINI_CAUSAL stream");

    let bmp_port_2 = free_port();
    let metrics_port_2 = free_port();
    let cfg_2 = write_collector_config(dir.path(), &nats_url, bmp_port_2, metrics_port_2, 30);
    let _collector_2 = spawn_collector(dir.path(), &cfg_2, "legacy");

    let reconciled = wait_for_stream_reconciled(
        &js,
        "ARANCINI_CAUSAL",
        &[
            "arancini.peers.>",
            "arancini.routers.>",
            "arancini.updates.>",
            "bgp.causal.extra.>",
        ],
    )
    .await;
    assert_eq!(
        reconciled.metadata.get("example.note").map(String::as_str),
        Some("kept")
    );
    assert_eq!(reconciled.max_bytes, 67_108_864);
    assert_eq!(reconciled.max_age, Duration::from_secs(24 * 60 * 60));
    println!(
        "EVIDENCE[stream-reconciled]: name={} owner={:?} subjects={:?} max_bytes={} max_age_secs={} metadata={:?}",
        reconciled.name,
        reconciled.metadata.get("serviceradar.owner"),
        reconciled.subjects,
        reconciled.max_bytes,
        reconciled.max_age.as_secs(),
        reconciled.metadata
    );
}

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

    // -------------------------------------------------------------------------
    // Session 1: Initiation -> Heartbeat -> Peer Up -> Announce -> Re-announce
    // -> Untracked/Explicit/Duplicate Withdraw -> Peer Down -> Termination
    // -------------------------------------------------------------------------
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
    assert!(!conn_id_1.is_empty());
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
    let sent_open = bgp_open_bytes(23_456, Some(4_200_000_001), [192, 0, 2, 1]);
    let recv_open = bgp_open_bytes(64_512, None, [192, 0, 2, 2]);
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
    // Expected 5 updates:
    //   0: announce 198.51.100.0/24 as_path=[64512]
    //   1: re-announce 198.51.100.0/24 as_path=[64513, 64512]
    //   (untracked withdraw 203.0.113.0/24 suppressed)
    //   2: announce 203.0.113.0/24 as_path=[64512]
    //   3: explicit withdraw 203.0.113.0/24
    //   (duplicate withdraw 203.0.113.0/24 suppressed)
    //   4: single synthetic withdraw 198.51.100.0/24 on Peer Down
    assert_eq!(
        update_events.len(),
        5,
        "expected exactly 5 updates (re-announce kept, untracked/duplicate withdraws suppressed, 1 synthetic withdraw): {update_events:#?}"
    );
    assert_eq!(update_events[0].payload["prefix_addr"], "198.51.100.0");
    assert_eq!(update_events[0].payload["announced"], true);
    assert_eq!(update_events[0].payload["synthetic"], false);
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

    let synth_withdraw = update_events[4];
    assert_eq!(synth_withdraw.payload["prefix_addr"], "198.51.100.0");
    assert_eq!(synth_withdraw.payload["prefix_len"], 24);
    assert_eq!(synth_withdraw.payload["announced"], false);
    assert_eq!(synth_withdraw.payload["synthetic"], true);

    // Crucial ordering regression: Peer Down MUST land in JetStream BEFORE synthetic withdraw.
    assert!(
        peer_down.seq < synth_withdraw.seq,
        "Peer Down (seq={}) must precede synthetic withdraw (seq={})",
        peer_down.seq,
        synth_withdraw.seq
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

    // -------------------------------------------------------------------------
    // Session 2: Abrupt TCP connection loss emits disconnected with a NEW connection_id
    // -------------------------------------------------------------------------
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

    // -------------------------------------------------------------------------
    // Adversarial boundary: Non-Initiation first frame rejected with zero events
    // -------------------------------------------------------------------------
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

#[test]
fn live_cli_rejects_invalid_peer_router_and_heartbeat_config_fields() {
    let dir = TempDir::new("invalid-config");
    let cases = [
        (
            "zero-heartbeat",
            serde_json::json!({
                "nats_url": "nats://127.0.0.1:4222",
                "router_heartbeat_interval_secs": 0
            }),
        ),
        (
            "excessive-heartbeat",
            serde_json::json!({
                "nats_url": "nats://127.0.0.1:4222",
                "router_heartbeat_interval_secs": 3601
            }),
        ),
        (
            "empty-peers-prefix",
            serde_json::json!({
                "nats_url": "nats://127.0.0.1:4222",
                "peers_subject_prefix": "   "
            }),
        ),
        (
            "empty-routers-prefix",
            serde_json::json!({
                "nats_url": "nats://127.0.0.1:4222",
                "routers_subject_prefix": ""
            }),
        ),
    ];

    for (name, cfg_json) in cases {
        let path = dir.path().join(format!("{name}.json"));
        fs::write(&path, serde_json::to_vec(&cfg_json).unwrap()).unwrap();
        let output = Command::new(bmp_collector_bin())
            .arg("--config")
            .arg(&path)
            .output()
            .expect("invoke serviceradar-bmp-collector with invalid config");
        assert!(
            !output.status.success(),
            "case {name} unexpectedly succeeded"
        );
        let stderr = String::from_utf8_lossy(&output.stderr);
        println!(
            "EVIDENCE[invalid-config-{name}]: exit={} stderr={}",
            output.status,
            stderr.trim()
        );
    }
}

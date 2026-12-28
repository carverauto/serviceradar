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

mod frames;
mod session;
mod vrf;
mod writer;
use frames::*;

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
            let payload = writer::project(raw.subject.as_str(), &raw.payload, raw.sequence);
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

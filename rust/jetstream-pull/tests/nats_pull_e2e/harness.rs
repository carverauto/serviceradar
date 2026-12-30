//! Test harness for live JetStream `nats-server` end-to-end tests.

use std::fs::File;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::stream;

pub(super) struct Proc(Child);

impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn nats_server_bin() -> Option<PathBuf> {
    let raw = std::env::var("NATS_SERVER_BIN").ok()?;
    let direct = Path::new(&raw);
    if direct.exists() {
        return Some(direct.to_path_buf());
    }
    let rf = runfiles::Runfiles::create().expect("NATS_SERVER_BIN requires Bazel runfiles");
    Some(rf.rlocation_from(&raw, "").expect("configured NATS_SERVER_BIN was not resolved"))
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

pub(super) struct TestNats {
    _proc: Proc,
    _dir: tempfile::TempDir,
    pub(super) port: u16,
    pub(super) client: async_nats::Client,
    pub(super) js: async_nats::jetstream::Context,
}

pub(super) async fn start_nats() -> Option<TestNats> {
    let Some(bin) = nats_server_bin() else {
        eprintln!("skipping live nats-server test: NATS_SERVER_BIN is not set");
        return None;
    };
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let port = free_port();
    let proc = Proc(
        Command::new(bin)
            .args(["-a", "127.0.0.1", "-p", &port.to_string(), "-js", "-sd"])
            .arg(root.join("js"))
            .stdout(File::create(root.join("nats.out")).unwrap())
            .stderr(File::create(root.join("nats.err")).unwrap())
            .spawn()
            .expect("spawn nats-server"),
    );

    let url = format!("nats://127.0.0.1:{port}");
    let deadline = Instant::now() + Duration::from_secs(15);
    let client = loop {
        if let Ok(c) = async_nats::connect(&url).await {
            break c;
        }
        assert!(
            Instant::now() < deadline,
            "nats-server never accepted connections"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let js = async_nats::jetstream::new(client.clone());
    Some(TestNats {
        _proc: proc,
        _dir: dir,
        port,
        client,
        js,
    })
}

pub(super) async fn create_stream_and_durable(
    js: &async_nats::jetstream::Context,
    stream_name: &str,
    subject: &str,
    durable_name: &str,
    ack_wait: Duration,
) -> stream::Stream {
    let s = js
        .create_stream(stream::Config {
            name: stream_name.to_string(),
            subjects: vec![subject.to_string()],
            ..Default::default()
        })
        .await
        .unwrap();
    s.create_consumer(consumer::pull::Config {
        durable_name: Some(durable_name.to_string()),
        ack_policy: AckPolicy::Explicit,
        ack_wait,
        max_deliver: -1,
        ..Default::default()
    })
    .await
    .unwrap();
    s
}

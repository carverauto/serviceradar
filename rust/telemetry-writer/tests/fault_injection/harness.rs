// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//! Shared `nats-server` and programmable fake StarRocks Stream Load harness.
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::stream;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener as TokioTcpListener;
pub struct Proc(Child);
impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
pub fn nats_server_bin() -> PathBuf {
    let raw = std::env::var("NATS_SERVER_BIN")
        .expect("fault_injection tests require NATS_SERVER_BIN to be set");
    let direct = Path::new(&raw);
    if direct.exists() {
        return direct.to_path_buf();
    }
    let rf = runfiles::Runfiles::create()
        .expect("failed to initialize Bazel runfiles while resolving NATS_SERVER_BIN");
    rf.rlocation_from(&raw, "")
        .unwrap_or_else(|| panic!("failed to resolve NATS_SERVER_BIN='{raw}' via runfiles"))
}

fn read_client_port(ports_dir: &Path, deadline: Instant) -> u16 {
    loop {
        if let Ok(entries) = fs::read_dir(ports_dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.extension().and_then(|s| s.to_str()) != Some("ports") {
                    continue;
                }
                if let Ok(raw) = fs::read_to_string(&path)
                    && let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw)
                    && let Some(url) = val
                        .get("nats")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_str())
                    && let Some((_, port_str)) = url.rsplit_once(':')
                    && let Ok(port) = port_str.parse::<u16>()
                {
                    return port;
                }
            }
        }
        assert!(
            Instant::now() < deadline,
            "nats-server never wrote ports file in {}",
            ports_dir.display()
        );
        std::thread::sleep(Duration::from_millis(25));
    }
}

pub struct TestNats {
    pub url: String,
    _proc: Proc,
    _dir: tempfile::TempDir,
    pub client: async_nats::Client,
    pub js: async_nats::jetstream::Context,
}

pub async fn start_nats() -> TestNats {
    let bin = nats_server_bin();
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let ports_dir = root.join("ports");
    fs::create_dir_all(&ports_dir).unwrap();

    let proc = Proc(
        Command::new(bin)
            .args(["-a", "127.0.0.1", "-p", "-1", "--ports_file_dir"])
            .arg(&ports_dir)
            .args(["-js", "-sd"])
            .arg(root.join("js"))
            .stdout(File::create(root.join("nats.out")).unwrap())
            .stderr(File::create(root.join("nats.err")).unwrap())
            .spawn()
            .expect("spawn nats-server"),
    );

    let deadline = Instant::now() + Duration::from_secs(15);
    let port = read_client_port(&ports_dir, deadline);
    let url = format!("nats://127.0.0.1:{port}");
    let client = loop {
        if let Ok(c) = async_nats::connect(&url).await {
            break c;
        }
        assert!(
            Instant::now() < deadline,
            "nats-server never accepted connections on port {port}"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let js = async_nats::jetstream::new(client.clone());
    TestNats {
        url,
        _proc: proc,
        _dir: dir,
        client,
        js,
    }
}

pub async fn create_stream_and_durable(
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

pub async fn wait_until_drained(
    client: &async_nats::Client,
    stream: &stream::Stream,
    durable_name: &str,
    timeout: Duration,
) {
    let _ = client.flush().await;
    let mut cinfo = stream
        .get_consumer::<consumer::pull::Config>(durable_name)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        let info = cinfo.info().await.unwrap();
        if info.num_ack_pending == 0 && info.num_pending == 0 {
            return;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "consumer '{durable_name}' did not drain: ack_pending={}, pending={}",
            info.num_ack_pending,
            info.num_pending
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

pub async fn publish_and_ack(
    js: &async_nats::jetstream::Context,
    subject: &str,
    body: impl Into<bytes::Bytes>,
) {
    js.publish(subject.to_owned(), body.into())
        .await
        .unwrap()
        .await
        .unwrap();
}

pub async fn bind_and_pull(
    js: &async_nats::jetstream::Context,
    stream: &str,
    durable: &str,
    cfg: jetstream_pull::PullConfig,
    batch: usize,
) -> jetstream_pull::PullSession {
    let binder = jetstream_pull::BindOnlyConsumer::new(js.clone(), stream, durable, cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();
    session.pull(batch, 1024 * 1024).await.unwrap();
    session
}

pub enum FakeResponse {
    Stall,
    Success { loaded_rows: u64 },
    Filtered {
        total_rows: u64,
        filtered_rows: u64,
    },
    Fail {
        status: u16,
        status_text: &'static str,
        message: String,
    },
}

pub struct FakeStarRocks {
    pub url: String,
    pub request_count: Arc<AtomicUsize>,
    pub stored_bodies: Arc<Mutex<Vec<String>>>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for FakeStarRocks {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub async fn start_fake_starrocks<F>(handler: F) -> FakeStarRocks
where
    F: Fn(usize, &str, &str) -> FakeResponse + Send + Sync + 'static,
{
    let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let url = format!("http://{addr}");
    let request_count = Arc::new(AtomicUsize::new(0));
    let stored_bodies = Arc::new(Mutex::new(Vec::new()));
    let count_clone = Arc::clone(&request_count);
    let bodies_clone = Arc::clone(&stored_bodies);
    let handler = Arc::new(handler);

    let task = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let count_c = Arc::clone(&count_clone);
            let bodies_c = Arc::clone(&bodies_clone);
            let handler_c = Arc::clone(&handler);
            tokio::spawn(async move {
                let mut reader = BufReader::new(stream);
                let mut request_line = String::new();
                if reader.read_line(&mut request_line).await.unwrap_or(0) == 0 {
                    return;
                }
                let mut content_length = 0usize;
                let mut expect_continue = false;
                let mut label = String::from("sr-fake");
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 {
                        return;
                    }
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        break;
                    }
                    if let Some((k, v)) = trimmed.split_once(':') {
                        if k.eq_ignore_ascii_case("content-length") {
                            content_length = v.trim().parse().unwrap_or(0);
                        } else if k.eq_ignore_ascii_case("expect")
                            && v.trim().eq_ignore_ascii_case("100-continue")
                        {
                            expect_continue = true;
                        } else if k.eq_ignore_ascii_case("label") {
                            label = v.trim().to_owned();
                        }
                    }
                }

                // Handle get_load_state reconciliation probes.
                if request_line.contains("get_load_state") {
                    let body = r#"{"state":"UNKNOWN"}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = reader.get_mut().write_all(resp.as_bytes()).await;
                    let _ = reader.get_mut().flush().await;
                    return;
                }

                if expect_continue {
                    let _ = reader
                        .get_mut()
                        .write_all(b"HTTP/1.1 100 Continue\r\n\r\n")
                        .await;
                    let _ = reader.get_mut().flush().await;
                }

                let mut body = vec![0u8; content_length];
                if content_length > 0 && reader.read_exact(&mut body).await.is_err() {
                    return;
                }
                let body_str = String::from_utf8_lossy(&body).into_owned();
                let req_idx = count_c.fetch_add(1, Ordering::SeqCst);

                let (http_status, json_body) = match handler_c(req_idx, &label, &body_str) {
                    FakeResponse::Stall => {
                        let _ = reader.read_u8().await;
                        return;
                    }
                    FakeResponse::Success { loaded_rows } => {
                        bodies_c.lock().unwrap().push(body_str);
                        let j = serde_json::json!({
                            "TxnId": (req_idx + 1) as i64,
                            "Label": label,
                            "Status": "Success",
                            "Message": "OK",
                            "NumberTotalRows": loaded_rows,
                            "NumberLoadedRows": loaded_rows,
                            "NumberFilteredRows": 0,
                        })
                        .to_string();
                        (200, j)
                    }
                    FakeResponse::Filtered {
                        total_rows,
                        filtered_rows,
                    } => {
                        let loaded = total_rows.saturating_sub(filtered_rows);
                        let j = serde_json::json!({
                            "TxnId": (req_idx + 1) as i64,
                            "Label": label,
                            "Status": "Fail",
                            "Message": "too many filtered rows",
                            "NumberTotalRows": total_rows,
                            "NumberLoadedRows": loaded,
                            "NumberFilteredRows": filtered_rows,
                            "ErrorURL": "http://127.0.0.1/error_log_example",
                        })
                        .to_string();
                        (200, j)
                    }
                    FakeResponse::Fail {
                        status,
                        status_text,
                        message,
                    } => {
                        let j = serde_json::json!({
                            "TxnId": -1,
                            "Label": label,
                            "Status": status_text,
                            "Message": message,
                            "NumberTotalRows": 0,
                            "NumberLoadedRows": 0,
                            "NumberFilteredRows": 0,
                        })
                        .to_string();
                        (status, j)
                    }
                };

                let reason = match http_status {
                    200 => "OK",
                    429 => "Too Many Requests",
                    503 => "Service Unavailable",
                    _ => "Error",
                };
                let resp = format!(
                    "HTTP/1.1 {http_status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{json_body}",
                    json_body.len()
                );
                let _ = reader.get_mut().write_all(resp.as_bytes()).await;
                let _ = reader.get_mut().flush().await;
            });
        }
    });

    FakeStarRocks {
        url,
        request_count,
        stored_bodies,
        task,
    }
}

pub async fn session_ack(
    session: &mut jetstream_pull::PullSession,
    handle: jetstream_pull::AckHandle,
) {
    session.mark_settled(&handle);
    let mut batcher = session.create_ack_batcher();
    batcher.queue_ack(handle);
    batcher.flush().await.unwrap();
}

use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::worker::routing::{DEFAULT_CONSUMER_BASE, durable_name};
use serviceradar_telemetry_writer::worker::{WorkerPool, WriterConfig};
use snapshot_client::{SnapshotManifest, SnapshotStorage, required_snapshots_for_dataset, sha256_hex};

pub struct RunningWorker {
    pub pool: Arc<WorkerPool>,
    thread: Option<std::thread::JoinHandle<()>>,
    pub stream: stream::Stream,
    pub durable: String,
}

impl Drop for RunningWorker {
    fn drop(&mut self) {
        self.pool.request_shutdown();
        self.thread.take().unwrap().join().unwrap();
    }
}

pub async fn run_worker(nats: &TestNats, store_url: &str, dataset: DatasetId) -> RunningWorker {
    if dataset.is_alert_feeding() {
        nats.js.create_key_value(async_nats::jetstream::kv::Config {
            bucket: jetstream_pull::DEFAULT_LEASE_BUCKET.into(), ..Default::default()
        }).await.unwrap();
    }
    let binding = serviceradar_telemetry_writer::worker::routing::active_bindings(&[dataset])[0];
    let mut durable = durable_name(DEFAULT_CONSUMER_BASE, binding.consumer);
    if dataset == DatasetId::Logs { durable.push_str("-b000"); }
    let subject = match dataset {
        DatasetId::ExposureSnapshots => "exposure.>",
        DatasetId::AvailabilityTransitions => "availability.transitions.>",
        DatasetId::EdgeRecord => "telemetry.edge-record.v1.>",
        DatasetId::EdgeRecordRecovery => "telemetry.edge-record-recovery.v1",
        DatasetId::Logs => "logs.>",
        _ => unreachable!(),
    };
    let stream = create_stream_and_durable(
        &nats.js, binding.stream, subject, &durable, Duration::from_secs(60),
    ).await;
    start_worker(&nats.url, store_url, dataset, stream, durable)
}

pub fn start_worker(
    url: &str, store_url: &str, dataset: DatasetId, stream: stream::Stream, durable: String,
) -> RunningWorker {
    let pool = worker_pool(url, store_url, dataset);
    launch(pool, stream, durable)
}
pub fn launch(pool: Arc<WorkerPool>, stream: stream::Stream, durable: String) -> RunningWorker {
    let runner = Arc::clone(&pool);
    let thread = Some(std::thread::spawn(move || runner.run().unwrap()));
    RunningWorker { pool, thread, stream, durable }
}

pub fn worker_pool(url: &str, store_url: &str, dataset: DatasetId) -> Arc<WorkerPool> {
    let mut cfg = WriterConfig::default_with_nats(url);
    cfg.initial_settings.publish_retry_backoff_max_ms = 1000;
    cfg.worker_count = 1;
    cfg.pin_cores = false;
    if dataset.is_alert_feeding() { cfg.require_cutover_marker = false; }
    cfg.ordered_block_ids = vec![0];
    if matches!(dataset, DatasetId::Logs | DatasetId::EdgeRecordRecovery) {
        cfg.lease_ttl = Duration::from_secs(2);
        cfg.lease_renew_interval = Duration::from_millis(400);
    }
    if let Ok(addr) = store_url.parse::<std::net::SocketAddr>() {
        cfg.cnpg = Some(serviceradar_telemetry_writer::worker::CnpgConfig {
            host: addr.ip().to_string(),
            port: addr.port(),
            database: "telemetry".into(),
            username: "writer".into(),
            password: String::new(),
            sslmode: "disable".into(),
            tls_server_name: None,
            ca_file: None,
            cert_file: None, key_file: None,
        });
    } else {
        cfg.starrocks_fe_url = Some(store_url.to_owned());
    }
    cfg.enabled_datasets = vec![dataset];
    seeded_pool(cfg, dataset)
}
pub fn seeded_pool(cfg: WriterConfig, dataset: DatasetId) -> Arc<WorkerPool> {
    let pool = Arc::new(WorkerPool::new(cfg));
    for name in required_snapshots_for_dataset(dataset.snapshot_key()) {
        let manifest = SnapshotManifest {
            name: name.as_str().to_owned(),
            version: 1,
            sha256: sha256_hex(b"{}"),
            published_at_ns: 1_768_478_400_000_000_000,
            storage: SnapshotStorage::Kv {
                bucket: snapshot_client::DEFAULT_MANIFEST_BUCKET.to_owned(),
                key: name.manifest_key().to_owned(),
            },
        };
        pool.snapshots().apply_snapshot_bytes(&manifest, b"{}").unwrap();
    }
    pool
}

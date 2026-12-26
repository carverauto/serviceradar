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

//! Gate W5: Single-replica idle memory and CPU footprint check.
//!
//! Launches a real idle `nats-server` with JetStream, creates an idle stream,
//! durable pull consumer, and snapshot manifest KV bucket, runs a live
//! single-worker `WorkerPool` / `CoreWorker` connected to that broker with
//! pre-populated settings snapshots until it reports ready and holds an open
//! long-poll pull (`num_waiting > 0`), lets it idle for at least 250 ms,
//! measures RSS and CPU time deltas via `getrusage`, and gracefully shuts it
//! down via `request_shutdown()`.

use std::fs::{self, File};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::{kv, stream};
use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::worker::routing::{DEFAULT_CONSUMER_BASE, durable_name};
use serviceradar_telemetry_writer::worker::{WorkerPool, WriterConfig};
use snapshot_client::{
    DEFAULT_MANIFEST_BUCKET, SnapshotManifest, SnapshotName, SnapshotRegistry, SnapshotStorage,
    sha256_hex,
};

/// Small-install idle RSS growth ceiling (128 MiB).
const MAX_IDLE_RSS_DELTA_BYTES: u64 = 128 * 1024 * 1024;
/// Idle measurement window (must be >= 250 ms).
const IDLE_WINDOW: Duration = Duration::from_millis(300);
/// Idle CPU ceiling over [`IDLE_WINDOW`] for a quiescent worker pool.
const MAX_IDLE_CPU_TIME: Duration = Duration::from_millis(50);

const IDLE_STREAM: &str = "k8s_inventory";
const IDLE_SUBJECT: &str = "inventory.k8s.nodes";
const IDLE_CONSUMER: &str = "K8S_NODES";

struct Proc(Child);

impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct ProbeServer {
    addr: std::net::SocketAddr,
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl ProbeServer {
    fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake store probe listener");
        listener
            .set_nonblocking(true)
            .expect("set probe listener nonblocking");
        let addr = listener.local_addr().expect("probe listener local_addr");
        let stop = Arc::new(AtomicBool::new(false));
        let stop_flag = Arc::clone(&stop);
        let handle = std::thread::Builder::new()
            .name("tw-footprint-probe".to_owned())
            .spawn(move || {
                while !stop_flag.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((stream, _)) => drop(stream),
                        Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(20));
                        }
                        Err(_) => break,
                    }
                }
            })
            .expect("spawn probe listener thread");
        Self {
            addr,
            stop,
            handle: Some(handle),
        }
    }
}

impl Drop for ProbeServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

struct UsageSample {
    cpu_time: Duration,
    max_rss_bytes: u64,
}

/// Samples CPU time and peak RSS via `getrusage`, failing loudly on error.
fn sample_rusage() -> UsageSample {
    // SAFETY: `rusage` is plain data and initialized before passing to `getrusage`.
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    assert_eq!(rc, 0, "getrusage(RUSAGE_SELF) failed with rc={rc}");
    let user = Duration::new(
        usage.ru_utime.tv_sec.max(0) as u64,
        usage.ru_utime.tv_usec.max(0) as u32 * 1000,
    );
    let sys = Duration::new(
        usage.ru_stime.tv_sec.max(0) as u64,
        usage.ru_stime.tv_usec.max(0) as u32 * 1000,
    );
    assert!(
        usage.ru_maxrss > 0,
        "getrusage(RUSAGE_SELF) returned non-positive ru_maxrss={}",
        usage.ru_maxrss
    );
    #[cfg(target_os = "linux")]
    let max_rss_bytes = (usage.ru_maxrss as u64).saturating_mul(1024);
    #[cfg(not(target_os = "linux"))]
    let max_rss_bytes = usage.ru_maxrss as u64;
    UsageSample {
        cpu_time: user + sys,
        max_rss_bytes,
    }
}

fn nats_server_bin() -> PathBuf {
    let raw = std::env::var("NATS_SERVER_BIN")
        .expect("footprint_test requires NATS_SERVER_BIN to be set");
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

fn spawn_nats(root: &Path) -> (Proc, String) {
    let ports_dir = root.join("ports");
    fs::create_dir_all(&ports_dir).expect("create ports dir");
    let proc = Proc(
        Command::new(nats_server_bin())
            .args(["-a", "127.0.0.1", "-p", "-1", "--ports_file_dir"])
            .arg(&ports_dir)
            .args(["-js", "-sd"])
            .arg(root.join("js"))
            .stdout(File::create(root.join("nats.out")).expect("create nats.out"))
            .stderr(File::create(root.join("nats.err")).expect("create nats.err"))
            .spawn()
            .expect("spawn nats-server"),
    );
    let port = read_client_port(&ports_dir, Instant::now() + Duration::from_secs(15));
    (proc, format!("nats://127.0.0.1:{port}"))
}

fn prepopulate_settings(registry: &SnapshotRegistry) {
    let payload = b"{}";
    let manifest = SnapshotManifest {
        name: SnapshotName::Settings.as_str().to_owned(),
        version: 1,
        sha256: sha256_hex(payload),
        published_at_ns: 1_768_478_400_000_000_000,
        storage: SnapshotStorage::Kv {
            bucket: DEFAULT_MANIFEST_BUCKET.to_owned(),
            key: SnapshotName::Settings.manifest_key().to_owned(),
        },
    };
    registry
        .apply_snapshot_bytes(&manifest, payload)
        .expect("prepopulate settings snapshot");
}

#[test]
fn single_replica_idle_rss_and_cpu_within_small_install_budget() {
    let dir = tempfile::tempdir().expect("create tempdir");
    let (_nats_proc, nats_url) = spawn_nats(dir.path());
    let probe = ProbeServer::start();
    let durable = durable_name(DEFAULT_CONSUMER_BASE, IDLE_CONSUMER);

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("build setup runtime");

    let (_client, idle_stream) = rt.block_on(async {
        let deadline = Instant::now() + Duration::from_secs(15);
        let client = loop {
            if let Ok(c) = async_nats::connect(&nats_url).await {
                break c;
            }
            assert!(
                Instant::now() < deadline,
                "nats-server at {nats_url} never accepted connections"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        let js = async_nats::jetstream::new(client.clone());
        js.create_key_value(kv::Config {
            bucket: DEFAULT_MANIFEST_BUCKET.to_owned(),
            ..Default::default()
        })
        .await
        .expect("create snapshot manifest KV bucket");
        let stream = js
            .create_stream(stream::Config {
                name: IDLE_STREAM.to_owned(),
                subjects: vec![IDLE_SUBJECT.to_owned()],
                ..Default::default()
            })
            .await
            .expect("create idle stream");
        stream
            .create_consumer(consumer::pull::Config {
                durable_name: Some(durable.clone()),
                ack_policy: AckPolicy::Explicit,
                ack_wait: Duration::from_secs(30),
                max_deliver: -1,
                ..Default::default()
            })
            .await
            .expect("create idle durable");
        (client, stream)
    });

    let mut cfg = WriterConfig::default_with_nats(&nats_url);
    cfg.worker_count = 1;
    cfg.pin_cores = false;
    cfg.require_cutover_marker = false;
    cfg.starrocks_fe_url = Some(format!("http://{}", probe.addr));
    cfg.enabled_datasets = vec![DatasetId::K8sNodes];
    cfg.health_publish_interval = Duration::from_secs(60);

    let usage_before = sample_rusage();
    let pool = Arc::new(WorkerPool::new(cfg));
    prepopulate_settings(&pool.snapshots());
    assert!(pool.snapshots().is_snapshot_ready(SnapshotName::Settings));

    let pool_run = Arc::clone(&pool);
    let pool_thread = std::thread::Builder::new()
        .name("tw-footprint-pool".to_owned())
        .spawn(move || pool_run.run())
        .expect("spawn WorkerPool thread");

    let bound_and_ready = rt.block_on(async {
        let mut consumer = idle_stream
            .get_consumer::<consumer::pull::Config>(&durable)
            .await
            .expect("lookup idle durable");
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            let ready = pool.health_state().is_ready();
            let waiting = consumer.info().await.expect("consumer info").num_waiting;
            if ready && waiting > 0 {
                break waiting;
            }
            assert!(
                Instant::now() < deadline,
                "live idle worker never became ready and bound durable '{durable}': ready={ready}, num_waiting={waiting}"
            );
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    });
    assert!(
        bound_and_ready > 0,
        "expected an open pull request on idle durable '{durable}'"
    );

    let idle_cpu_before = sample_rusage().cpu_time;
    let wall_start = Instant::now();
    std::thread::sleep(IDLE_WINDOW);
    let wall_elapsed = wall_start.elapsed();
    let usage_after = sample_rusage();

    pool.request_shutdown();
    pool_thread
        .join()
        .expect("WorkerPool thread panicked")
        .expect("WorkerPool exited with error");

    let rss_delta = usage_after
        .max_rss_bytes
        .saturating_sub(usage_before.max_rss_bytes);
    let cpu_delta = usage_after.cpu_time.saturating_sub(idle_cpu_before);
    eprintln!(
        "footprint: max_rss_before={} B, max_rss_after={} B, max_rss_delta={} B ({:.2} MiB), idle_cpu_delta={cpu_delta:?} over wall={wall_elapsed:?}",
        usage_before.max_rss_bytes,
        usage_after.max_rss_bytes,
        rss_delta,
        rss_delta as f64 / (1024.0 * 1024.0)
    );
    assert!(
        rss_delta < MAX_IDLE_RSS_DELTA_BYTES,
        "live idle WorkerPool RSS delta {} bytes exceeded {} byte small-install budget",
        rss_delta,
        MAX_IDLE_RSS_DELTA_BYTES
    );
    assert!(
        cpu_delta < MAX_IDLE_CPU_TIME,
        "live idle WorkerPool CPU time {cpu_delta:?} over {wall_elapsed:?} exceeded {MAX_IDLE_CPU_TIME:?}"
    );
}

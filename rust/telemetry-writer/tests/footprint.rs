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

use std::fs::{self, File};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::{kv, stream};
use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::worker::routing::{
    DEFAULT_CONSUMER_BASE, active_bindings, block_durable_name, durable_name,
};
use serviceradar_telemetry_writer::worker::{CnpgConfig, WorkerPool, WriterConfig};
use snapshot_client::{
    DEFAULT_MANIFEST_BUCKET, SnapshotManifest, SnapshotName, SnapshotRegistry, SnapshotStorage,
    sha256_hex,
};

/// Small-install idle RSS growth ceiling (128 MiB).
const MAX_IDLE_RSS_DELTA_BYTES: u64 = 128 * 1024 * 1024;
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
                let mut connections = Vec::new();
                while !stop_flag.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            stream
                                .set_read_timeout(Some(Duration::from_secs(2)))
                                .unwrap();
                            let mut len = [0; 4];
                            stream.read_exact(&mut len).unwrap();
                            let mut startup = vec![0; u32::from_be_bytes(len) as usize - 4];
                            stream.read_exact(&mut startup).unwrap();
                            assert_eq!(&startup[..4], &[0, 3, 0, 0]);
                            stream
                                .write_all(b"R\0\0\0\x08\0\0\0\0Z\0\0\0\x05I")
                                .unwrap();
                            connections.push(stream);
                        }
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

fn prepopulate(registry: &SnapshotRegistry, name: SnapshotName) {
    let payload = b"{}";
    let manifest = SnapshotManifest {
        name: name.as_str().to_owned(),
        version: 1,
        sha256: sha256_hex(payload),
        published_at_ns: 1_768_478_400_000_000_000,
        storage: SnapshotStorage::Kv {
            bucket: DEFAULT_MANIFEST_BUCKET.to_owned(),
            key: name.manifest_key().to_owned(),
        },
    };
    registry
        .apply_snapshot_bytes(&manifest, payload)
        .expect("prepopulate snapshot");
}

#[test]
fn single_replica_idle_rss_and_cpu_within_small_install_budget() {
    let dir = tempfile::tempdir().expect("create tempdir");
    let (_nats_proc, nats_url) = spawn_nats(dir.path());
    let probe = ProbeServer::start();
    let mut cfg = WriterConfig::default_with_nats(&nats_url);
    cfg.cnpg = Some(CnpgConfig {
        host: probe.addr.ip().to_string(),
        port: probe.addr.port(),
        database: "telemetry".into(),
        username: "writer".into(),
        password: String::new(),
        sslmode: "disable".into(),
        tls_server_name: None,
        ca_file: None,
        cert_file: None,
        key_file: None,
    });
    let shard_count = serviceradar_telemetry_writer::worker::routing::ORDERED_SHARD_COUNT;
    let durable = block_durable_name(DEFAULT_CONSUMER_BASE, "LOGS", shard_count - 1);
    let soak = Duration::from_secs(
        std::env::var("FOOTPRINT_SOAK_SECS")
            .map_or(5, |value| value.parse().expect("invalid soak duration")),
    );
    assert!(soak >= Duration::from_secs(5));

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("build setup runtime");

    let (_client, idle_stream, leases, count) = rt.block_on(async {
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
        let leases = js
            .create_key_value(kv::Config {
                bucket: cfg.lease_bucket.clone(),
                ..Default::default()
            })
            .await
            .unwrap();
        let marker = js
            .create_key_value(kv::Config {
                bucket: cfg.cutover_marker_bucket.clone(),
                ..Default::default()
            })
            .await
            .unwrap();
        marker
            .put(&cfg.cutover_marker_key, "open".into())
            .await
            .unwrap();
        js.create_stream(stream::Config {
            name: "HEALTH".into(),
            subjects: vec![
                "serviceradar.telemetry_writer.health.>".into(),
                "metrics.event_writer.>".into(),
                "metrics.ingestion_lanes".into(),
            ],
            storage: stream::StorageType::Memory,
            max_messages: 8,
            ..Default::default()
        })
        .await
        .unwrap();
        let active = cfg.active_datasets();
        let bindings = active_bindings(&active);
        let mut expected = vec![
            "ANALYTICS_INVENTORY",
            "ANALYTICS_PREDICTIONS",
            "ARANCINI_CAUSAL",
            "ARANCINI_PEERS",
            "EVENTS",
            "FALCO",
            "LOGS",
            "METRICS",
            "PDNS_OCSF",
            "SIEM_CAUSAL",
            "SNMP_TRAPS",
            "TRIVY",
        ];
        if active.contains(&DatasetId::AxisMqtt) {
            expected.push("MQTT_EVENTS");
        }
        expected.sort_unstable();
        let mut leased = Vec::new();
        let mut sharded = Vec::new();
        let mut count = 0;
        for binding in &bindings {
            let stream = js
                .get_or_create_stream(stream::Config {
                    name: binding.stream.into(),
                    subjects: vec![format!("idle.{}.>", binding.stream)],
                    storage: stream::StorageType::Memory,
                    ..Default::default()
                })
                .await
                .unwrap();
            if binding.block_leased
                && !matches!(
                    binding.dataset,
                    DatasetId::EdgeRecord | DatasetId::EdgeRecordRecovery
                )
            {
                leased.push(binding.consumer);
            }
            if binding.sharded_blocks {
                sharded.push(binding.consumer);
            }
            for block in 0..if binding.sharded_blocks {
                shard_count
            } else {
                1
            } {
                let name = if binding.sharded_blocks {
                    block_durable_name(DEFAULT_CONSUMER_BASE, binding.consumer, block)
                } else {
                    durable_name(&cfg.consumer_base, binding.consumer)
                };
                stream
                    .create_consumer(consumer::pull::Config {
                        durable_name: Some(name),
                        filter_subject: format!(
                            "idle.{}.{}.b{block:03}",
                            binding.stream, binding.consumer
                        ),
                        ack_policy: AckPolicy::Explicit,
                        ack_wait: Duration::from_secs(30),
                        max_deliver: -1,
                        ..Default::default()
                    })
                    .await
                    .unwrap();
                count += 1;
            }
        }
        leased.sort_unstable();
        assert_eq!(leased, expected, "ordered durable coverage");
        sharded.sort_unstable();
        assert_eq!(sharded, ["EVENTS", "LOGS", "METRICS"]);
        // Only the high-volume bindings fan out over ordered shards.
        assert_eq!(
            count,
            bindings.len() + sharded.len() * usize::from(shard_count - 1)
        );
        (
            client,
            js.get_stream("events").await.unwrap(),
            leases,
            count,
        )
    });
    assert!(count >= 3 * usize::from(shard_count));
    let workers = cfg.worker_count;
    let usage_before = sample_rusage();
    let pool = Arc::new(WorkerPool::new(cfg));
    for name in SnapshotName::ALL {
        prepopulate(&pool.snapshots(), name);
    }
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
        let deadline = Instant::now() + Duration::from_secs(90);
        loop {
            assert!(!pool_thread.is_finished(), "worker pool exited before readiness");
            let ready = pool.health_state().is_ready();
            let waiting = consumer.info().await.expect("consumer info").num_waiting;
            if ready && waiting > 0 && pool.health_state().totals().active_leases == u64::from(shard_count) {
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

    let health = pool.health_state();
    assert_eq!(health.report().consumer_lag.len(), count);
    let last_lease_key = format!("block.{:03}", shard_count - 1);
    let revision = || {
        rt.block_on(leases.entry(&last_lease_key))
            .unwrap()
            .unwrap()
            .revision
    };
    let initial_revision = revision();
    let resources = || {
        (
            fs::read_dir("/proc/self/fd").unwrap().count(),
            fs::read_dir("/proc/self/task").unwrap().count(),
        )
    };
    let (fds, threads) = resources();
    assert!(threads >= workers && fds >= workers);
    let idle_cpu_before = sample_rusage().cpu_time;
    let wall_start = Instant::now();
    while wall_start.elapsed() < soak {
        std::thread::sleep(Duration::from_secs(1));
        assert!(health.is_ready());
        assert_eq!(health.totals().active_leases, u64::from(shard_count));
        let (open, running) = resources();
        assert!(open <= fds + workers + 4 && running <= threads + 2);
    }
    eprintln!("idle workers={workers} fds={fds} threads={threads}");
    let deadline = Instant::now() + Duration::from_secs(2);
    while revision() <= initial_revision {
        assert!(
            Instant::now() < deadline,
            "last ordered shard lease was not renewed"
        );
        std::thread::sleep(Duration::from_millis(25));
    }
    assert_eq!(health.totals().messages_acked, 0);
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
    let cpu_limit = wall_elapsed / 6;
    assert!(
        cpu_delta < cpu_limit,
        "live idle WorkerPool CPU time {cpu_delta:?} over {wall_elapsed:?} exceeded {cpu_limit:?}"
    );
}

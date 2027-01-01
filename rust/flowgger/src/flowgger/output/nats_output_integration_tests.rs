use super::*;
use std::net::TcpListener;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::sync_channel;

#[path = "nats_output_stream_limit_tests.rs"]
mod stream_limit_tests;
#[path = "nats_output_stream_permission_tests.rs"]
mod stream_permission_tests;

struct Broker {
    process: Child,
    _storage: tempfile::TempDir,
    url: String,
}

impl Broker {
    fn start() -> Self {
        Self::start_with::<&str>(&[])
    }

    fn start_with<A: AsRef<std::ffi::OsStr>>(extra: &[A]) -> Self {
        Self::start_with_store(5_000_000_000, "", extra)
    }

    /// Without `max_file_store` the broker derives it from the free disk space.
    fn start_with_store<A: AsRef<std::ffi::OsStr>>(
        max_file_store: u64,
        permissions: &str,
        extra: &[A],
    ) -> Self {
        let config = format!("jetstream {{ max_file_store: {max_file_store} }}\n{permissions}");
        Self::start_with_config(&config, extra)
    }

    fn start_with_config<A: AsRef<std::ffi::OsStr>>(settings: &str, extra: &[A]) -> Self {
        let address = TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let storage = tempfile::tempdir().unwrap();
        let config = storage.path().join("nats.conf");
        std::fs::write(&config, settings).unwrap();
        let executable = std::env::var("NATS_SERVER_BIN").unwrap_or_else(|_| "nats-server".into());
        let process = Command::new(executable)
            .args(["--jetstream", "--addr", "127.0.0.1", "--port"])
            .arg(address.port().to_string())
            .arg("--store_dir")
            .arg(storage.path())
            .arg("-c")
            .arg(&config)
            .args(extra)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("start the declared NATS test broker (Cargo requires nats-server on PATH)");
        Self {
            process,
            _storage: storage,
            url: format!("nats://{address}"),
        }
    }

    async fn connect(&mut self) -> jetstream::Context {
        self.connect_with(ConnectOptions::new).await
    }

    async fn connect_with(&mut self, options: impl Fn() -> ConnectOptions) -> jetstream::Context {
        jetstream::new(self.client_with(options).await)
    }

    async fn client_with(&mut self, options: impl Fn() -> ConnectOptions) -> async_nats::Client {
        timeout(Duration::from_secs(5), async {
            loop {
                if let Some(status) = self.process.try_wait().unwrap() {
                    panic!("NATS test broker exited before becoming ready: {status}");
                }
                match options().connect(&self.url).await {
                    Ok(client) => return client,
                    Err(_) => sleep(Duration::from_millis(10)).await,
                }
            }
        })
        .await
        .expect("NATS test broker did not become ready")
    }
}

impl Broker {
    /// The broker numbers client connections in the order it accepts them, so
    /// the difference between two readings counts every connection in between.
    async fn next_client_id(&self) -> u64 {
        async_nats::connect(&self.url)
            .await
            .unwrap()
            .server_info()
            .client_id
    }
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

use normalized::tests::{bodies, framed};

fn record_frame(ruleset: &str, body: &str) -> Vec<u8> {
    framed(ruleset, &[body]).pop().unwrap()
}

// Choose the body so that the actual OTLP request (without its private
// digest prefix) fills exactly the requested publish budget.
fn sized_record(letter: u8, size: usize) -> Vec<u8> {
    for padding in 0..=24 {
        let frame = record_frame("", &char::from(letter).to_string().repeat(size - padding));
        if frame.len() == size + 1 {
            return frame;
        }
    }
    panic!("Could not build a {size} byte OTLP request")
}
fn worker(
    url: &str,
    count: usize,
    bytes: usize,
) -> (NATSWorker, std::sync::mpsc::SyncSender<Vec<u8>>) {
    worker_with(url, count, bytes, 250, "")
}

fn worker_with(
    url: &str,
    count: usize,
    bytes: usize,
    timeout_ms: u64,
    extra: &str,
) -> (NATSWorker, std::sync::mpsc::SyncSender<Vec<u8>>) {
    let config = Config::from_string(&format!(
        r#"
[output]
nats_url = "{url}"
nats_stream = "SYNTHETIC_LOGS"
nats_subject = "logs.normalized.syslog"
nats_batch_max_records = 1
nats_timeout = {timeout_ms}
nats_connect_attempts = 5
nats_connect_initial_backoff_ms = 10
nats_connect_max_backoff_ms = 20
nats_max_inflight = {count}
nats_max_inflight_bytes = {bytes}
{extra}
"#,
    ))
    .unwrap();
    let (tx, rx) = sync_channel(8);
    (
        NATSWorker {
            cfg: NATSOutput::new(&config).cfg,
            arx: Arc::new(Mutex::new(rx)),
        },
        tx,
    )
}

#[test]
fn named_domain_stores_normalized_syslog_with_expected_stream_and_message_id() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let mut broker = Broker::start_with_config::<&str>(
            r#"jetstream { domain: "SYNTHETIC_EDGE", max_file_store: 5000000000 }"#,
            &[],
        );
        let client = broker.client_with(ConnectOptions::new).await;
        let js = jetstream::with_domain(client, "SYNTHETIC_EDGE");
        let (worker, tx) = worker_with(
            &broker.url,
            1,
            4096,
            2_000,
            r#"nats_domain = "SYNTHETIC_EDGE""#,
        );
        tx.send(record_frame("sha256:synthetic", "edge record"))
            .unwrap();
        drop(tx);
        timeout(Duration::from_secs(10), worker.run())
            .await
            .expect("the publisher did not drain the named domain's ACK")
            .unwrap();

        let stream = js.get_stream("SYNTHETIC_LOGS").await.unwrap();
        assert_eq!(stream.cached_info().state.messages, 1);
        let record = stream.get_raw_message(1).await.unwrap();
        assert_eq!(record.subject.as_str(), "logs.normalized.syslog");
        let header = |name: &str| record.headers.get(name).map(|v| v.to_string());
        assert_eq!(
            header("Nats-Expected-Stream").as_deref(),
            Some("SYNTHETIC_LOGS")
        );
        assert!(header("Nats-Msg-Id").is_some_and(|id| !id.trim().is_empty()));
        assert_eq!(
            header("Content-Type").as_deref(),
            Some("application/x-protobuf")
        );
        assert_eq!(
            header("Sr-Log-Schema").as_deref(),
            Some("otlp-normalized-v1")
        );
        assert_eq!(header("Sr-Ruleset-Id").as_deref(), Some("sha256:synthetic"));
        let batch = Batch {
            payload: record.payload.to_vec(),
            ruleset: String::new(),
            records: 0,
        };
        assert_eq!(bodies(&batch), ["edge record"]);
    });
}

#[test]
fn pending_acknowledgments_obey_count_and_byte_limits_and_retries_deduplicate() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        // Each case makes a different configured bound the limiting factor.
        // Suppress real broker ACKs, observe stored records independently, then
        // restore ACKs so ambiguous retries exercise JetStream deduplication.
        for (count_limit, byte_limit, expected_pending) in [(2, 1024, 2), (8, 256, 2), (1, 1024, 1)]
        {
            let mut broker = Broker::start();
            let js = broker.connect().await;
            let mut stream = js
                .create_stream(jetstream::stream::Config {
                    name: "SYNTHETIC_LOGS".into(),
                    subjects: vec!["logs.normalized.syslog".into()],
                    no_ack: true,
                    duplicate_window: Duration::from_secs(120),
                    ..Default::default()
                })
                .await
                .unwrap();
            let (worker, tx) = worker(&broker.url, count_limit, byte_limit);
            for sequence in 0..6 {
                tx.send(sized_record(b'a' + sequence, 128)).unwrap();
            }
            drop(tx);
            let publishing = tokio::spawn(worker.run());
            timeout(Duration::from_secs(5), async {
                loop {
                    let stored = stream.info().await.unwrap().state.messages;
                    assert!(
                        stored <= expected_pending,
                        "publisher exceeded its pending ACK budget"
                    );
                    if stored == expected_pending {
                        break;
                    }
                    assert!(
                        !publishing.is_finished(),
                        "publisher exited before filling its window"
                    );
                    sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .expect("publisher did not fill its available ACK window");
            sleep(Duration::from_millis(75)).await;
            assert_eq!(
                stream.info().await.unwrap().state.messages,
                expected_pending
            );
            assert!(
                !publishing.is_finished(),
                "queue closure must drain outstanding ACKs"
            );

            let mut config = stream.info().await.unwrap().config.clone();
            config.no_ack = false;
            js.update_stream(config).await.unwrap();
            timeout(Duration::from_secs(5), publishing)
                .await
                .expect("publisher failed to drain after ACKs were restored")
                .unwrap()
                .unwrap();
            assert_eq!(
                stream.info().await.unwrap().state.messages,
                6,
                "ambiguous retries must not store duplicate records"
            );
            let mut payloads = std::collections::BTreeSet::new();
            let mut message_ids = std::collections::BTreeSet::new();
            for sequence in 1..=6 {
                let record = stream.get_raw_message(sequence).await.unwrap();
                payloads.insert(record.payload.to_vec());
                message_ids.insert(record.headers.get("Nats-Msg-Id").unwrap().to_string());
            }
            let expected: std::collections::BTreeSet<_> = (0..6)
                .map(|sequence| sized_record(b'a' + sequence, 128)[1..].to_vec())
                .collect();
            assert_eq!(payloads, expected);
            assert_eq!(message_ids.len(), 6);
        }
    });
}

#[test]
fn record_larger_than_publish_byte_budget_is_dropped_without_stopping_worker() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let mut broker = Broker::start();
        let js = broker.connect().await;
        let (worker, tx) = worker(&broker.url, 2, 128);
        let valid = sized_record(b'v', 64);
        tx.send(sized_record(b'x', 129)).unwrap();
        tx.send(valid.clone()).unwrap();
        drop(tx);
        timeout(Duration::from_secs(5), worker.run())
            .await
            .expect("worker did not drain after dropping oversized record")
            .expect("oversized record must be dropped instead of failing the worker");
        let mut stream = js.get_stream("SYNTHETIC_LOGS").await.unwrap();
        assert_eq!(stream.info().await.unwrap().state.messages, 1);
        let stored = stream.get_raw_message(1).await.unwrap();
        assert_eq!(stored.payload.as_ref(), &valid[1..]);
    });
}

#[test]
fn records_failing_together_share_one_replacement_connection() {
    const PENDING: u64 = 8;
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let mut broker = Broker::start();
        let js = broker.connect().await;
        // The broker stores each record but withholds its ACK, so every pending
        // record reaches its ACK timeout on the same connection.
        let mut stream = js
            .create_stream(jetstream::stream::Config {
                name: "SYNTHETIC_LOGS".into(),
                subjects: vec!["logs.normalized.syslog".into()],
                no_ack: true,
                duplicate_window: Duration::from_secs(120),
                ..Default::default()
            })
            .await
            .unwrap();
        let (worker, tx) = worker_with(&broker.url, PENDING as usize, 1024 * 1024, 1_000, "");
        for sequence in 0..PENDING as u8 {
            tx.send(sized_record(b'a' + sequence, 64)).unwrap();
        }
        drop(tx);
        let publishing = tokio::spawn(worker.run());
        timeout(Duration::from_secs(5), async {
            while stream.info().await.unwrap().state.messages < PENDING {
                assert!(
                    !publishing.is_finished(),
                    "publisher exited before its records were pending"
                );
                sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("publisher did not send every admitted record");
        // Exclude startup connections from the retry budget. At most one new
        // control connection and one publisher should serve the whole window.
        let before = broker.next_client_id().await;

        // Restore ACKs before the first timeout. The original attempts stay
        // unacknowledged; the retries are acknowledged as duplicates.
        let mut config = stream.info().await.unwrap().config.clone();
        config.no_ack = false;
        js.update_stream(config).await.unwrap();
        timeout(Duration::from_secs(10), publishing)
            .await
            .expect("publisher failed to drain after ACKs were restored")
            .unwrap()
            .unwrap();

        // Subtract the final observation connection itself.
        let replacements = broker.next_client_id().await - before - 1;
        assert!(
            replacements >= 1,
            "the ACK timeouts never replaced the publisher connection"
        );
        assert!(
            replacements <= 2,
            "{replacements} replacement connections for {PENDING} records that failed together"
        );
        assert_eq!(stream.info().await.unwrap().state.messages, PENDING);
    });
}

#[test]
fn certificate_policy_without_managed_tls_inputs_fails_closed() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        // The broker accepts plain connections, so only the configured policy
        // can keep this record from being published.
        let mut broker = Broker::start();
        let js = broker.connect().await;
        let (worker, tx) = worker_with(
            &broker.url,
            2,
            1024,
            250,
            r#"nats_cert_policy_file = "/synthetic/absent/nats-policy.json""#,
        );
        tx.send(sized_record(b'x', 64)).unwrap();
        drop(tx);
        let error = timeout(Duration::from_secs(5), worker.run())
            .await
            .unwrap()
            .unwrap_err();
        assert!(
            error.contains("NATS initial connection failed")
                && error.contains("managed NATS TLS requires a CA file"),
            "{error}"
        );
        assert!(
            js.get_stream("SYNTHETIC_LOGS").await.is_err(),
            "an unmanaged connection reached the broker"
        );
    });
}

#[path = "nats_output/batch_tests.rs"]
mod batch_tests;
#[path = "nats_output/publish_tests.rs"]
mod publish_tests;
#[path = "nats_output/tls_tests.rs"]
mod tls_tests;

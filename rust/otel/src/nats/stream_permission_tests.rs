//! [`ensure_stream`] against a broker that does not let the collector change
//! the stream.

use crate::nats::NATSConfig;
use crate::nats::stream::*;
use async_nats::ConnectOptions;
use async_nats::jetstream;
use std::fs;
use std::io::{BufRead, BufReader};
use std::process::{Child, ChildStderr, Command, Stdio};
use std::time::Duration;

/// A broker on which the owner may do anything and everyone else may not create
/// or update a stream.
struct Broker {
    process: Child,
    _stderr: BufReader<ChildStderr>,
    _storage: tempfile::TempDir,
    url: String,
}

impl Broker {
    fn start() -> Self {
        let storage = tempfile::tempdir().unwrap();
        let config = storage.path().join("nats.conf");
        fs::write(
            &config,
            format!(
                r#"
listen: "127.0.0.1:-1"
jetstream {{ store_dir: {:?} }}
no_auth_user: collector
authorization {{
  users = [
    {{ user: owner, password: synthetic }}
    {{
      user: collector
      password: synthetic
      permissions: {{
        publish: {{ allow: ">", deny: ["$JS.API.STREAM.CREATE.>", "$JS.API.STREAM.UPDATE.>"] }}
      }}
    }}
  ]
}}
"#,
                storage.path().join("js")
            ),
        )
        .unwrap();
        let executable = std::env::var("NATS_SERVER_BIN").unwrap_or_else(|_| "nats-server".into());
        let mut process = Command::new(executable)
            .arg("-c")
            .arg(&config)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("start the declared NATS test broker (Cargo requires nats-server on PATH)");
        let mut stderr = BufReader::new(process.stderr.take().unwrap());
        let mut log = String::new();
        // The broker picks its own port and logs it before it reports readiness.
        while !log.contains("Server is ready") {
            assert_ne!(
                stderr.read_line(&mut log).unwrap(),
                0,
                "NATS test broker exited before becoming ready: {log}"
            );
        }
        let (_, listening) = log
            .split_once("Listening for client connections on ")
            .unwrap();
        let url = format!("nats://{}", listening.lines().next().unwrap());
        Self {
            process,
            // Closing the pipe would stop the broker at its next log line.
            _stderr: stderr,
            _storage: storage,
            url,
        }
    }

    async fn create_stream(&self, name: &str, subjects: &[&str]) {
        let owner = ConnectOptions::with_user_and_password("owner".into(), "synthetic".into())
            .connect(&self.url)
            .await
            .unwrap();
        jetstream::new(owner)
            .create_stream(jetstream::stream::Config {
                name: name.into(),
                subjects: subjects.iter().map(ToString::to_string).collect(),
                ..Default::default()
            })
            .await
            .unwrap();
    }

    async fn collector(&self) -> jetstream::Context {
        let mut js = jetstream::new(async_nats::connect(&self.url).await.unwrap());
        js.set_timeout(Duration::from_secs(1));
        js
    }
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

#[tokio::test]
async fn refused_update_is_accepted_only_when_the_stream_covers_every_required_subject() {
    let config = NATSConfig {
        stream: "events".to_string(),
        subject: "otel".to_string(),
        logs_subject: Some("logs.otel".to_string()),
        ..NATSConfig::default()
    };

    let covering = Broker::start();
    covering
        .create_stream("events", &["otel.>", "logs.>", "rum.beacons.>"])
        .await;
    ensure_stream(&covering.collector().await, &config)
        .await
        .expect("a stream that covers every required subject is usable as it is");

    let partial = Broker::start();
    partial
        .create_stream("events", &["otel.traces.>", "logs.>", "rum.beacons.>"])
        .await;
    let error = ensure_stream(&partial.collector().await, &config)
        .await
        .unwrap_err()
        .to_string();
    assert!(error.contains(r#"["otel.metrics.>"]"#), "{error}");
}

#[tokio::test]
async fn concurrent_owner_and_collector_preserve_both_subjects_and_the_owner_limit() {
    use serviceradar_cert_policy::nats_stream_limit::ensure_shared_stream;

    let broker = Broker::start();
    let config = NATSConfig {
        stream: "SHARED".to_string(),
        subject: "synthetic.otel".to_string(),
        logs_subject: Some("synthetic.logs".to_string()),
        max_bytes: 1_048_576,
        stream_replicas: 1,
        ..NATSConfig::default()
    };
    broker
        .create_stream("SHARED", &["synthetic.existing"])
        .await;
    let client = ConnectOptions::with_user_and_password("owner".into(), "synthetic".into())
        .connect(&broker.url)
        .await
        .unwrap();
    let js = jetstream::new(client);

    // Start both read-modify-write operations in the same executor turn.
    let (owner, collector) = tokio::join!(
        ensure_stream(&js, &config),
        ensure_shared_stream(
            &js,
            "SHARED",
            vec!["synthetic.syslog".into()],
            1,
            Some(4096)
        )
    );
    owner.unwrap();
    collector.unwrap();
    let stream = js.get_stream("SHARED").await.unwrap();
    let stored = &stream.cached_info().config;
    assert_eq!(stored.metadata["serviceradar.owner"], "otel-log-collector");
    assert_eq!(stored.max_bytes, 1_048_576);
    for subject in [
        "synthetic.existing",
        "synthetic.logs",
        "synthetic.syslog",
        "synthetic.otel.traces.>",
        "synthetic.otel.metrics.>",
    ] {
        assert!(
            stored.subjects.iter().any(|s| s == subject),
            "missing {subject} in {:?}",
            stored.subjects
        );
    }
}

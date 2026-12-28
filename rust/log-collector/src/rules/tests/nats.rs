use super::*;
use crate::config::NatsRulesConfig;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

const BUCKET: &str = "serviceradar-zen-rules";

struct Broker {
    process: Child,
    port: u16,
    config: PathBuf,
}

impl Broker {
    /// Starts a JetStream server storing under `dir`, in `domain`.
    fn start(dir: &Path, port: u16, domain: &str) -> Self {
        let config = dir.join("nats.conf");
        std::fs::write(
            &config,
            format!(
                "listen: 127.0.0.1:{port}\njetstream {{ store_dir: {:?}, domain: {domain:?} }}\n",
                dir.join("store")
            ),
        )
        .unwrap();
        Self::spawn(config, port)
    }

    fn spawn(config: PathBuf, port: u16) -> Self {
        let executable = std::env::var("NATS_SERVER_BIN").unwrap_or_else(|_| "nats-server".into());
        let process = Command::new(executable)
            .arg("-c")
            .arg(&config)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("start the NATS test broker (Cargo needs nats-server on PATH)");
        Self {
            process,
            port,
            config,
        }
    }

    fn url(&self) -> String {
        format!("nats://127.0.0.1:{}", self.port)
    }

    /// The bucket as an administrator sees it, once the server answers.
    async fn bucket(&mut self, domain: &str) -> kv::Store {
        let deadline = Instant::now() + Duration::from_secs(10);
        let client = loop {
            if let Some(status) = self.process.try_wait().unwrap() {
                panic!("NATS test broker exited: {status}");
            }
            match async_nats::connect(self.url()).await {
                Ok(client) => break client,
                Err(_) if Instant::now() < deadline => {
                    tokio::time::sleep(Duration::from_millis(20)).await
                }
                Err(error) => panic!("NATS test broker did not start: {error}"),
            }
        };
        jetstream::with_domain(client, domain)
            .create_key_value(kv::Config {
                bucket: BUCKET.to_owned(),
                history: 1,
                max_bytes: 1 << 20,
                ..Default::default()
            })
            .await
            .unwrap()
    }

    fn stop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }

    fn restart(&mut self) {
        self.stop();
        *self = Self::spawn(self.config.clone(), self.port);
    }
}

impl Drop for Broker {
    fn drop(&mut self) {
        self.stop();
    }
}

/// [`status`] on the real clock, failing after 30 seconds.
async fn settled(rules: &ActiveRules, wanted: impl Fn(&RulesStatus) -> bool) -> RulesStatus {
    match tokio::time::timeout(Duration::from_secs(30), status(rules, wanted)).await {
        Ok(status) => status,
        Err(_) => panic!("status stayed {:?}", rules.status()),
    }
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn follow_bucket(url: String, domain: &str) -> Arc<ActiveRules> {
    let rules = Arc::new(ActiveRules::new("events", "logs.syslog"));
    let bucket = NatsBucket(NatsRulesConfig {
        url,
        domain: Some(domain.to_owned()),
        bucket: BUCKET.to_owned(),
        creds_file: None,
        tls: None,
    });
    tokio::spawn(follow(bucket, rules.clone()));
    rules
}

#[tokio::test]
async fn the_bucket_is_fetched_then_watched_through_its_jetstream_domain() {
    let dir = tempfile::tempdir().unwrap();
    let mut broker = Broker::start(dir.path(), free_port(), "edge_site01");
    let bucket = broker.bucket("edge_site01").await;
    bucket.put(KEY, two_rules().into()).await.unwrap();

    let rules = follow_bucket(broker.url(), "edge_site01");
    settled(&rules, |status| *status == current(TWO_RULES)).await;

    bucket.put(KEY, no_rules().into()).await.unwrap();
    settled(&rules, |status| *status == current(NO_RULES)).await;

    bucket.delete(KEY).await.unwrap();
    let stale = settled(&rules, |status| matches!(status, RulesStatus::Stale { .. })).await;
    assert_eq!(
        stale,
        RulesStatus::Stale {
            digest: NO_RULES.to_owned(),
            problem: format!("no rule bundle is published at {KEY}"),
        }
    );

    // A domain the bucket is not in is not read.
    let elsewhere = follow_bucket(broker.url(), "edge_site02");
    let missing = settled(&elsewhere, |status| {
        matches!(status, RulesStatus::Missing { problem: Some(_) })
    })
    .await;
    assert!(
        matches!(&missing, RulesStatus::Missing { problem: Some(problem) }
            if problem.starts_with("could not connect to NATS bucket serviceradar-zen-rules")),
        "{missing:?}"
    );
}

#[tokio::test]
async fn a_lost_connection_leaves_the_ruleset_stale_until_the_bucket_is_back() {
    let dir = tempfile::tempdir().unwrap();
    let mut broker = Broker::start(dir.path(), free_port(), "hub");
    broker
        .bucket("hub")
        .await
        .put(KEY, two_rules().into())
        .await
        .unwrap();
    let rules = follow_bucket(broker.url(), "hub");
    settled(&rules, |status| *status == current(TWO_RULES)).await;

    broker.stop();
    let stale = settled(&rules, |status| matches!(status, RulesStatus::Stale { .. })).await;
    assert!(matches!(stale, RulesStatus::Stale { digest, .. } if digest == TWO_RULES));

    broker.restart();
    broker
        .bucket("hub")
        .await
        .put(KEY, no_rules().into())
        .await
        .unwrap();
    settled(&rules, |status| *status == current(NO_RULES)).await;
}

mod leaf;

#[tokio::test]
async fn rule_reader_enforces_the_managed_leaf_policy_before_dialing() {
    let config: NatsRulesConfig = toml::from_str(
        r#"
        url = "tls://127.0.0.1:1"
        [tls]
        cert_file = "/synthetic/client.pem"
        key_file = "/synthetic/client-key.pem"
        cert_policy_local_leaf_file = "/synthetic/leaf.json"
        "#,
    )
    .unwrap();
    let err = NatsBucket(config).connect().await.err().unwrap();
    assert!(
        err.contains("local leaf binding requires a managed certificate policy file"),
        "{err}"
    );

    let config: NatsRulesConfig = toml::from_str(
        r#"
        url = "tls://127.0.0.1:1"
        [tls]
        cert_file = "/synthetic/client.pem"
        key_file = "/synthetic/client-key.pem"
        cert_policy_file = "/synthetic/policy.json"
        "#,
    )
    .unwrap();
    let err = NatsBucket(config).connect().await.err().unwrap();
    assert!(err.contains("managed NATS TLS requires a CA file"), "{err}");
}

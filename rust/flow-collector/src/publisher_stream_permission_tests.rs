//! Stream setup against a broker that does not let the collector change a
//! stream.

use super::*;
use std::io::{BufRead, BufReader};
use std::process::{Child, ChildStderr, Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

/// A broker on which the owner may do anything and everyone else may not publish
/// to the denied subjects.
struct Broker {
    process: Child,
    _stderr: BufReader<ChildStderr>,
    storage: PathBuf,
    url: String,
}

impl Broker {
    /// The collector may not create or update any stream.
    fn start() -> Self {
        Self::denying(&["$JS.API.STREAM.CREATE.>", "$JS.API.STREAM.UPDATE.>"])
    }

    fn denying(denied: &[&str]) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let storage = std::env::temp_dir().join(format!(
            "flow-collector-nats-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&storage).unwrap();
        let config = storage.join("nats.conf");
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
        publish: {{ allow: ">", deny: {denied:?} }}
      }}
    }}
  ]
}}
"#,
                storage.join("js")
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
            storage,
            url,
        }
    }

    async fn owner(&self) -> jetstream::Context {
        let owner = ConnectOptions::with_user_and_password("owner".into(), "synthetic".into())
            .connect(&self.url)
            .await
            .unwrap();
        jetstream::new(owner)
    }

    async fn create_stream(&self, name: &str, subjects: &[&str]) {
        self.owner()
            .await
            .create_stream(jetstream::stream::Config {
                name: name.into(),
                subjects: subjects.iter().map(ToString::to_string).collect(),
                ..Default::default()
            })
            .await
            .unwrap();
    }

    async fn update_stream(&self, name: &str, subjects: &[&str]) {
        self.owner()
            .await
            .update_stream(jetstream::stream::Config {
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
        let _ = fs::remove_dir_all(&self.storage);
    }
}

fn subjects(subjects: &[&str]) -> Vec<String> {
    subjects.iter().map(ToString::to_string).collect()
}

#[tokio::test]
async fn refused_update_is_accepted_only_when_the_stream_covers_every_published_subject() {
    let published = subjects(&["flows.raw.netflow", "flows.raw.sflow"]);
    // A subject the collector only remembers from an earlier start.
    let target = subjects(&[
        "flows.raw.netflow",
        "flows.raw.remembered",
        "flows.raw.sflow",
    ]);
    let ensure = async |broker: &Broker| {
        ensure_flows_stream(
            &broker.collector().await,
            "flows",
            &target,
            &published,
            1024 * 1024,
            Duration::from_secs(3600),
            1,
        )
        .await
    };

    let covering = Broker::start();
    covering
        .create_stream("flows", &["flows.raw.netflow", "flows.raw.sflow"])
        .await;
    let (_, stored) = ensure(&covering)
        .await
        .expect("a stream that covers every published subject is usable as it is");
    // The caller records these as owned, so the remembered subject must stay.
    for subject in &target {
        assert!(stored.contains(subject), "{subject} missing in {stored:?}");
    }

    let partial = Broker::start();
    partial.create_stream("flows", &["flows.raw.netflow"]).await;
    let error = ensure(&partial).await.unwrap_err().to_string();
    assert!(error.contains("'flows.raw.sflow'"), "{error}");
}

#[tokio::test]
async fn refused_rehome_is_accepted_only_for_subjects_the_collector_does_not_publish() {
    let published = subjects(&["flows.raw.netflow", "flows.raw.sflow"]);
    let rehome = async |broker: &Broker, marker: &Path| {
        rehome_subjects_from_events(&broker.collector().await, &published, "flows", marker).await
    };

    let unrelated = Broker::start();
    unrelated
        .create_stream("events", &["logs.example", "flows.raw.ipfix"])
        .await;
    let marker = unrelated.storage.join("rehome.json");
    // An earlier start took one subject off events and failed on the other.
    write_rehome_marker(
        &marker,
        &RehomeMarker {
            target_stream: "flows".into(),
            subjects: subjects(&["flows.raw.detached", "flows.raw.ipfix"]),
        },
    )
    .unwrap();
    let (moved, held) = rehome(&unrelated, marker.as_path())
        .await
        .expect("a subject the collector does not publish may stay on events");
    assert_eq!(moved, subjects(&["flows.raw.detached"]));
    assert_eq!(held, subjects(&["flows.raw.ipfix"]));
    let recorded = load_rehome_marker(&marker).unwrap().unwrap();
    assert_eq!(recorded.subjects, subjects(&["flows.raw.detached"]));

    let blocking = Broker::start();
    blocking
        .create_stream(
            "events",
            &["logs.example", "flows.raw.netflow", "flows.raw.ipfix.>"],
        )
        .await;
    let marker = blocking.storage.join("rehome.json");
    write_rehome_marker(
        &marker,
        &RehomeMarker {
            target_stream: "flows".into(),
            subjects: subjects(&["flows.raw.detached", "flows.raw.ipfix.v9"]),
        },
    )
    .unwrap();
    let error = rehome(&blocking, marker.as_path())
        .await
        .unwrap_err()
        .to_string();
    assert!(error.contains("flows.raw.netflow"), "{error}");
    // Only the subject that already left events stays recorded.
    let recorded = load_rehome_marker(&marker).unwrap().unwrap();
    assert_eq!(recorded.subjects, subjects(&["flows.raw.detached"]));
}

/// A start that fails because events keeps a published subject must not leave
/// subjects in the marker that a later start would require of the flows stream.
#[tokio::test]
async fn a_start_after_a_refused_rehome_does_not_require_subjects_that_never_left_events() {
    let broker = Broker::start();
    broker
        .create_stream(
            "events",
            &["logs.example", "flows.raw.netflow", "flows.raw.ipfix"],
        )
        .await;
    let config: Arc<Config> = Arc::new(
        serde_json::from_value(serde_json::json!({
            "nats_url": broker.url,
            "stream_name": "flows",
            "stream_subjects": ["flows.raw.netflow"],
            "stream_max_bytes": 1024 * 1024,
            "stream_replicas": 1,
            "rehome_state_path": broker.storage.join("rehome.json"),
            "listeners": []
        }))
        .unwrap(),
    );
    let start = async || {
        let (_flows, rx) = mpsc::channel(1);
        Publisher::new(
            config.clone(),
            rx,
            Arc::new(HostSliceMetricsRegistry::new(vec![])),
        )
        .connect_once()
        .await
        .map(|_| ())
    };

    let error = start().await.unwrap_err().to_string();
    assert!(error.contains("flows.raw.netflow"), "{error}");
    assert!(load_rehome_marker(&rehome_state_path(&config)).unwrap().is_none());

    // The owner moves the published subject and drops the unused one.
    broker.update_stream("events", &["logs.example"]).await;
    broker.create_stream("flows", &["flows.raw.netflow"]).await;

    start()
        .await
        .expect("the flows stream covers every subject this collector publishes to");
}

/// The collector may change its own stream but not `events`, which holds a
/// subject that the marker and the ownership inventory still name.
#[tokio::test]
async fn startup_finishes_when_events_keeps_a_subject_the_collector_does_not_publish() {
    let broker = Broker::denying(&["$JS.API.STREAM.UPDATE.events"]);
    broker
        .create_stream("events", &["logs.example", "flows.raw.ipfix"])
        .await;
    broker
        .create_stream("flows", &["flows.raw.netflow", "flows.raw.sflow"])
        .await;
    let config: Config = serde_json::from_value(serde_json::json!({
        "nats_url": broker.url,
        "stream_name": "flows",
        "stream_subjects": ["flows.raw.netflow", "flows.raw.sflow"],
        "stream_max_bytes": 1024 * 1024,
        "stream_replicas": 1,
        "rehome_state_path": broker.storage.join("rehome.json"),
        "listeners": []
    }))
    .unwrap();
    let marker = rehome_state_path(&config);
    write_rehome_marker(
        &marker,
        &RehomeMarker {
            target_stream: "flows".into(),
            subjects: subjects(&["flows.raw.ipfix"]),
        },
    )
    .unwrap();
    let inventory = ownership_state_path(&config);
    write_ownership_inventory(
        &inventory,
        &OwnershipInventory {
            stream: "flows".into(),
            subjects: subjects(&["flows.raw.ipfix", "flows.raw.netflow", "flows.raw.sflow"]),
        },
    )
    .unwrap();

    let (_flows, rx) = mpsc::channel(1);
    let mut publisher = Publisher::new(
        Arc::new(config),
        rx,
        Arc::new(HostSliceMetricsRegistry::new(vec![])),
    );
    publisher
        .connect_once()
        .await
        .expect("the flows stream covers every published subject");

    assert!(load_rehome_marker(&marker).unwrap().is_none());
    let owned = load_ownership_inventory(&inventory).unwrap().unwrap();
    assert_eq!(
        owned.subjects,
        subjects(&["flows.raw.netflow", "flows.raw.sflow"])
    );
}

/// A retry on the same publisher takes the subjects waiting to move from the
/// marker alone, not from what an earlier refused attempt held in memory.
#[tokio::test]
async fn a_retry_after_a_refused_rehome_does_not_require_subjects_that_never_left_events() {
    let broker = Broker::start();
    broker
        .create_stream(
            "events",
            &["logs.example", "flows.raw.netflow", "flows.raw.ipfix"],
        )
        .await;
    let config: Config = serde_json::from_value(serde_json::json!({
        "nats_url": broker.url,
        "stream_name": "flows",
        "stream_subjects": ["flows.raw.netflow"],
        "stream_max_bytes": 1024 * 1024,
        "stream_replicas": 1,
        "rehome_state_path": broker.storage.join("rehome.json"),
        "listeners": []
    }))
    .unwrap();
    let marker = rehome_state_path(&config);
    write_rehome_marker(
        &marker,
        &RehomeMarker {
            target_stream: "flows".into(),
            subjects: subjects(&["flows.raw.netflow", "flows.raw.ipfix"]),
        },
    )
    .unwrap();
    let inventory = ownership_state_path(&config);
    let (_flows, rx) = mpsc::channel(1);
    let mut publisher = Publisher::new(
        Arc::new(config),
        rx,
        Arc::new(HostSliceMetricsRegistry::new(vec![])),
    );

    let error = publisher.connect_once().await.unwrap_err().to_string();
    assert!(error.contains("flows.raw.netflow"), "{error}");
    assert!(load_rehome_marker(&marker).unwrap().is_none());

    // The owner moves the published subject and drops the unused one.
    broker.update_stream("events", &["logs.example"]).await;
    broker.create_stream("flows", &["flows.raw.netflow"]).await;

    publisher
        .connect_once()
        .await
        .expect("the flows stream covers every subject this collector publishes to");
    let owned = load_ownership_inventory(&inventory).unwrap().unwrap();
    assert_eq!(owned.subjects, subjects(&["flows.raw.netflow"]));
}

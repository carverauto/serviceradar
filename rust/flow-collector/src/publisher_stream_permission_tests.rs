//! [`ensure_flows_stream`] against a broker that does not let the collector
//! change the stream.

use super::*;
use std::io::{BufRead, BufReader};
use std::process::{Child, ChildStderr, Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

/// A broker on which the owner may do anything and everyone else may not create
/// or update a stream.
struct Broker {
    process: Child,
    _stderr: BufReader<ChildStderr>,
    storage: PathBuf,
    url: String,
}

impl Broker {
    fn start() -> Self {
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
        publish: {{ allow: ">", deny: ["$JS.API.STREAM.CREATE.>", "$JS.API.STREAM.UPDATE.>"] }}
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
    assert_eq!(stored, published);

    let partial = Broker::start();
    partial.create_stream("flows", &["flows.raw.netflow"]).await;
    let error = ensure(&partial).await.unwrap_err().to_string();
    assert!(error.contains("'flows.raw.sflow'"), "{error}");
}

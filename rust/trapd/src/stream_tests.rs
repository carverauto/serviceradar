use super::*;
use async_nats::jetstream::{self, stream::Config as StreamConfig};
use serviceradar_cert_policy::nats_stream_limit::DEFAULT_MAX_BYTES;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

struct Broker {
    process: Child,
    storage: tempfile::TempDir,
}

impl Broker {
    fn start() -> Self {
        let storage = tempfile::tempdir().unwrap();
        let executable = std::env::var("NATS_SERVER_BIN").unwrap_or_else(|_| "nats-server".into());
        // Without max_file_store the broker derives it from the free disk space.
        let config = storage.path().join("nats.conf");
        fs::write(&config, "jetstream { max_file_store: 5000000000 }").unwrap();
        // The broker picks a free port and writes it to the ports file.
        let process = Command::new(executable)
            .args(["--jetstream", "--addr", "127.0.0.1", "--port", "-1"])
            .arg("--store_dir")
            .arg(storage.path())
            .arg("-c")
            .arg(&config)
            .arg("--ports_file_dir")
            .arg(storage.path())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("start the declared NATS test broker");
        Self { process, storage }
    }

    fn url(&self) -> Option<String> {
        let ports = std::fs::read_dir(self.storage.path())
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| path.extension().is_some_and(|ext| ext == "ports"))?;
        let ports: serde_json::Value = serde_json::from_slice(&fs::read(ports).ok()?).ok()?;
        Some(ports["nats"][0].as_str()?.to_owned())
    }

    async fn connect(&mut self) -> jetstream::Context {
        let ready = async {
            loop {
                if let Some(status) = self.process.try_wait().unwrap() {
                    panic!("NATS test broker exited before becoming ready: {status}");
                }
                if let Some(url) = self.url()
                    && let Ok(client) = async_nats::connect(url).await
                {
                    return jetstream::new(client);
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        tokio::time::timeout(Duration::from_secs(10), ready)
            .await
            .expect("NATS test broker did not become ready")
    }
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

fn config(stream: &str, subject: &str) -> Config {
    serde_json::from_value(serde_json::json!({
        "listen_addr": "127.0.0.1:0",
        "nats_url": "nats://127.0.0.1:4222",
        "stream_name": stream,
        "subject": subject,
    }))
    .unwrap()
}

#[tokio::test]
async fn every_stream_trapd_uses_has_a_size_limit() {
    let mut broker = Broker::start();
    let js = broker.connect().await;
    js.create_stream(StreamConfig {
        name: "INSTALLED".into(),
        subjects: vec!["synthetic.installed".into()],
        ..Default::default()
    })
    .await
    .unwrap();

    for (stream, subject, configured, expected) in [
        ("NEW", "synthetic.new", None, DEFAULT_MAX_BYTES),
        ("SIZED", "synthetic.sized", Some(4_096), 4_096),
        ("INSTALLED", "synthetic.installed", None, DEFAULT_MAX_BYTES),
    ] {
        ensure_stream(&js, &config(stream, subject), configured)
            .await
            .unwrap();
        let limit = js
            .get_stream(stream)
            .await
            .unwrap()
            .cached_info()
            .config
            .max_bytes;
        assert_eq!(limit, expected, "{stream}");
    }
}

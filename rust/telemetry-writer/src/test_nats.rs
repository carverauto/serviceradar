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

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

pub struct Proc(pub(crate) Child);
impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
pub fn nats_server_bin() -> PathBuf {
    test_binary("NATS_SERVER_BIN")
}

pub(crate) fn test_binary(name: &str) -> PathBuf {
    let raw = std::env::var(name).unwrap_or_else(|_| panic!("integration test requires {name}"));
    let direct = Path::new(&raw);
    if direct.exists() {
        return direct.to_path_buf();
    }
    let rf = runfiles::Runfiles::create().expect("failed to initialize Bazel runfiles");
    rf.rlocation_from(&raw, "")
        .unwrap_or_else(|| panic!("failed to resolve {name}='{raw}' via runfiles"))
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
    #[allow(dead_code)]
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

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

//! Cluster harness for the 2-node NATS hub + edge leaf E2E test.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use chrono::DateTime;
use serviceradar_telemetry_writer::arena::{CSV_COLUMN_SEP, CSV_ROW_DELIM};
use serviceradar_telemetry_writer::tables::LOGS_COLUMNS;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener as TokioTcpListener;

pub const EDGE_DOMAIN: &str = "edge_00000000000040008000000000000001";
pub const SYNTHETIC_TS_MICROS: i64 = 1_768_478_400_000_000;
pub const UNREACHABLE_PORT: u16 = 1;
const HUB_USER: &str = "hub-admin-01";
const HUB_PASSWORD: &str = "synthetic-hub-pass-01";
const LEAF_USER: &str = "leaf-edge-01";
const LEAF_PASSWORD: &str = "synthetic-leaf-pass-01";
/// Mirrors `ServiceRadar.Edge.ManagedComponentNatsPermissions.raw_telemetry_subjects/0`.
const RAW_TELEMETRY_DENY: &str =
    r#"["logs.>", "otel.>", "flows.raw.>", "traps.snmp.>", "arancini.>", "events.>", "metrics.>"]"#;

fn leaf_allow_subjects() -> String {
    // Mirrors `ServiceRadar.Edge.ManagedComponentNatsPermissions.for_component/1` for `nats-leaf`.
    format!(
        r#"["$JS.{EDGE_DOMAIN}.API.>", "$JS.S.>", "$JSC.R.>", "$JS.FC.>", "$JS.ACK.>", "_INBOX.>", "serviceradar.control.>"]"#
    )
}

pub struct Proc(Child);

impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

pub struct RecordingStarRocks {
    pub url: String,
    pub stored_rows: Arc<Mutex<Vec<StoredLogRow>>>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for RecordingStarRocks {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub fn nats_server_bin() -> PathBuf {
    let raw = std::env::var("NATS_SERVER_BIN")
        .expect("leaf_to_hub_e2e requires NATS_SERVER_BIN to be set");
    let direct = Path::new(&raw);
    if direct.exists() {
        return direct.to_path_buf();
    }
    let rf = runfiles::Runfiles::create()
        .expect("failed to initialize Bazel runfiles while resolving NATS_SERVER_BIN");
    rf.rlocation_from(&raw, "")
        .unwrap_or_else(|| panic!("failed to resolve NATS_SERVER_BIN='{raw}' via runfiles"))
}

pub fn write_hub_config(path: &Path, store_dir: &Path) {
    let allow = leaf_allow_subjects();
    let cfg = format!(
        r#"
host: "127.0.0.1"
port: -1
jetstream {{
  store_dir: "{}"
}}
authorization {{
  users: [
    {{
      user: "{HUB_USER}"
      password: "{HUB_PASSWORD}"
    }}
    {{
      user: "{LEAF_USER}"
      password: "{LEAF_PASSWORD}"
      permissions: {{
        publish: {{
          allow: {allow}
          deny: {RAW_TELEMETRY_DENY}
        }}
        subscribe: {{
          allow: {allow}
          deny: {RAW_TELEMETRY_DENY}
        }}
      }}
    }}
  ]
}}
leafnodes {{
  host: "127.0.0.1"
  port: -1
}}
"#,
        store_dir.display()
    );
    fs::write(path, cfg).unwrap();
}

pub fn write_leaf_config(path: &Path, remote_leaf_port: u16, store_dir: &Path) {
    let cfg = format!(
        r#"
host: "127.0.0.1"
port: -1
jetstream {{
  domain: "{EDGE_DOMAIN}"
  store_dir: "{}"
}}
leafnodes {{
  remotes = [
    {{
      url: "nats-leaf://{LEAF_USER}:{LEAF_PASSWORD}@127.0.0.1:{remote_leaf_port}"
      deny_exports: {RAW_TELEMETRY_DENY}
    }}
  ]
}}
"#,
        store_dir.display()
    );
    fs::write(path, cfg).unwrap();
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

fn read_leaf_port(err_path: &Path, deadline: Instant) -> u16 {
    const MARKER: &str = "Listening for leafnode connections on ";
    loop {
        if let Ok(raw) = fs::read_to_string(err_path) {
            for line in raw.lines() {
                if let Some(addr) = line.split(MARKER).nth(1)
                    && let Some((_, port_str)) = addr.trim().rsplit_once(':')
                    && let Ok(port) = port_str.parse::<u16>()
                {
                    return port;
                }
            }
        }
        assert!(
            Instant::now() < deadline,
            "nats-server never logged leafnode listen port in {}",
            err_path.display()
        );
        std::thread::sleep(Duration::from_millis(25));
    }
}

pub async fn spawn_and_connect(
    bin: &Path,
    cfg_path: &Path,
    log_prefix: &Path,
    expect_leaf_port: bool,
) -> (Proc, async_nats::Client, u16, Option<u16>) {
    let out_path = log_prefix.with_extension("out");
    let err_path = log_prefix.with_extension("err");
    let ports_dir = log_prefix.with_extension("ports");
    fs::create_dir_all(&ports_dir).unwrap();

    let proc = Proc(
        Command::new(bin)
            .arg("-c")
            .arg(cfg_path)
            .arg("--ports_file_dir")
            .arg(&ports_dir)
            .stdout(File::create(&out_path).unwrap())
            .stderr(File::create(&err_path).unwrap())
            .spawn()
            .expect("spawn nats-server"),
    );

    let deadline = Instant::now() + Duration::from_secs(30);
    let client_port = read_client_port(&ports_dir, deadline);
    let leaf_port = expect_leaf_port.then(|| read_leaf_port(&err_path, deadline));

    let url = format!("nats://127.0.0.1:{client_port}");
    let client = loop {
        let res = if expect_leaf_port {
            async_nats::ConnectOptions::with_user_and_password(
                HUB_USER.to_owned(),
                HUB_PASSWORD.to_owned(),
            )
            .connect(&url)
            .await
        } else {
            async_nats::connect(&url).await
        };
        if let Ok(c) = res {
            break c;
        }
        assert!(
            Instant::now() < deadline,
            "nats-server on port {client_port} never accepted connections"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    (proc, client, client_port, leaf_port)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyntheticLogBatch {
    /// Original event timestamp in Unix nanoseconds.
    pub timestamp: i64,
    pub severity_text: String,
    pub severity_number: i32,
    pub service_name: String,
    pub source_ip: String,
    pub body: String,
}

impl SyntheticLogBatch {
    pub fn encode(&self) -> Vec<u8> {
        use super::wire::*;
        let mut record = Vec::new();
        encode_fixed64_field(1, self.timestamp as u64, &mut record);
        encode_varint_field(2, self.severity_number as u64, &mut record);
        encode_str_field(3, &self.severity_text, &mut record);
        let mut body = Vec::new();
        encode_str_field(1, &self.body, &mut body);
        encode_bytes_field(5, &body, &mut record);
        for (key, value) in [
            ("serviceradar.column.service_name", &self.service_name),
            ("serviceradar.column.source_ip", &self.source_ip),
        ] {
            encode_bytes_field(6, &encode_kv_string(key, value), &mut record);
        }
        let mut scope = Vec::new();
        encode_bytes_field(2, &record, &mut scope);
        let mut resource = Vec::new();
        encode_bytes_field(2, &scope, &mut resource);
        let mut request = Vec::new();
        encode_bytes_field(1, &resource, &mut request);
        request
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredLogRow {
    pub id: String,
    pub timestamp: String,
    pub service_name: String,
    pub body: String,
}

pub fn expected_timestamp_str(timestamp_us: i64) -> String {
    DateTime::from_timestamp_micros(timestamp_us)
        .expect("valid synthetic timestamp")
        .format("%Y-%m-%d %H:%M:%S%.6f")
        .to_string()
}

pub fn synthetic_batch(seq: u64) -> SyntheticLogBatch {
    let ts_us = SYNTHETIC_TS_MICROS + (seq as i64) * 1_000_000;
    SyntheticLogBatch {
        // Original historical timestamps preserved across outage and replay.
        timestamp: ts_us * 1_000,
        severity_text: "INFO".to_owned(),
        severity_number: 9,
        service_name: "edge-syslog.example.com".to_owned(),
        source_ip: "192.0.2.10".to_owned(),
        body: format!("synthetic log {seq} from host01.example.com 192.0.2.10"),
    }
}

pub async fn publish_to_leaf(
    leaf_js: &async_nats::jetstream::Context,
    batch: &SyntheticLogBatch,
    seq: u64,
) {
    let mut headers = HeaderMap::new();
    headers.insert("Nats-Msg-Id", format!("leaf-msg-{seq:04}"));
    headers.insert("Sr-Log-Schema", "otlp-normalized-v1");
    let payload = batch.encode();
    let ack = leaf_js
        .publish_with_headers("logs.normalized.syslog", headers, payload.into())
        .await
        .unwrap()
        .await
        .unwrap();
    assert_eq!(ack.stream, "events");
    assert!(!ack.duplicate);
}

fn parse_csv_rows(body: &[u8]) -> Vec<StoredLogRow> {
    let mut out = Vec::new();
    let row_delim = CSV_ROW_DELIM;
    let col_sep = CSV_COLUMN_SEP;
    for raw_row in body.split(|&b| b == row_delim) {
        if raw_row.is_empty() {
            continue;
        }
        let cols: Vec<&[u8]> = raw_row.split(|&b| b == col_sep).collect();
        assert_eq!(
            cols.len(),
            LOGS_COLUMNS.len(),
            "transformed CSV row column count mismatch: expected {}, got {}",
            LOGS_COLUMNS.len(),
            cols.len()
        );
        let col = |idx: usize| {
            std::str::from_utf8(cols[idx])
                .expect("utf8 csv column")
                .to_owned()
        };
        out.push(StoredLogRow {
            id: col(0),
            timestamp: col(1),
            body: col(5),
            service_name: col(6),
        });
    }
    out
}

pub async fn start_recording_starrocks() -> RecordingStarRocks {
    let listener = TokioTcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let url = format!("http://{addr}");
    let stored_rows: Arc<Mutex<Vec<StoredLogRow>>> = Arc::new(Mutex::new(Vec::new()));
    let stored_c = Arc::clone(&stored_rows);

    let task = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let stored_inner = Arc::clone(&stored_c);
            tokio::spawn(async move {
                let mut reader = BufReader::new(stream);
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).await.unwrap_or(0) == 0 {
                    return;
                }
                let mut content_length = 0usize;
                let mut expect_continue = false;
                let mut label = String::from("sr-leaf");
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap_or(0) == 0 {
                        return;
                    }
                    let t = line.trim();
                    if t.is_empty() {
                        break;
                    }
                    if let Some((k, v)) = t.split_once(':') {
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
                let parsed = parse_csv_rows(&body);
                let loaded = parsed.len() as u64;
                stored_inner.lock().unwrap().extend(parsed);
                let json = serde_json::json!({
                    "TxnId": 1,
                    "Label": label,
                    "Status": "Success",
                    "Message": "OK",
                    "NumberTotalRows": loaded,
                    "NumberLoadedRows": loaded,
                    "NumberFilteredRows": 0,
                })
                .to_string();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{json}",
                    json.len()
                );
                let _ = reader.get_mut().write_all(resp.as_bytes()).await;
                let _ = reader.get_mut().flush().await;
            });
        }
    });

    RecordingStarRocks {
        url,
        stored_rows,
        task,
    }
}

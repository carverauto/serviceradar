// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Minimal zero-dependency loopback NATS/JetStream client for replay benchmarks.

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

/// A disposable `nats-server` child. `shutdown` stops it gracefully; if the
/// broker is dropped without that (a panic or early error), `Drop` kills and
/// reaps the child.
pub struct DisposableBroker {
    executable: String,
    child: Option<Child>,
    pid: u32,
    pub port: u16,
}

impl Drop for DisposableBroker {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl DisposableBroker {
    pub fn start(executable: &str, dir: &Path) -> Self {
        fs::create_dir_all(dir).expect("create broker dir");
        let store_dir = dir.join("store");
        let log_path = dir.join("broker.log");
        let child = Command::new(executable)
            .args([
                "-js",
                "-a",
                "127.0.0.1",
                "-p",
                "-1",
                "-sd",
                store_dir.to_str().expect("utf8 store dir"),
                "--ports_file_dir",
                dir.to_str().expect("utf8 ports dir"),
                "-l",
                log_path.to_str().expect("utf8 log path"),
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn nats-server");
        let pid = child.id();
        let mut broker = Self {
            executable: executable.to_string(),
            child: Some(child),
            pid,
            port: 0,
        };
        let ports_file = dir.join(format!("nats-server_{pid}.ports"));
        let deadline = Instant::now() + Duration::from_secs(30);
        let body = loop {
            if let Ok(text) = fs::read_to_string(&ports_file) {
                break text;
            }
            assert!(
                Instant::now() < deadline,
                "disposable nats-server did not publish ports file"
            );
            thread::sleep(Duration::from_millis(50));
        };
        broker.port = parse_nats_port(&body);
        broker
    }

    pub fn connect(&self) -> NatsConn {
        NatsConn::connect(self.port)
    }

    pub fn shutdown(mut self) {
        let status = Command::new(&self.executable)
            .args(["--signal", &format!("quit={}", self.pid)])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .expect("signal nats-server quit");
        assert!(status.success(), "nats-server quit signal failed");
        let mut child = self.child.take().expect("broker child is running");
        let exit = child.wait().expect("wait nats-server");
        assert!(exit.success(), "nats-server exited with {exit}");
    }
}

fn parse_nats_port(json: &str) -> u16 {
    let marker = "nats://127.0.0.1:";
    let start = json
        .find(marker)
        .unwrap_or_else(|| panic!("unexpected ports file: {json}"))
        + marker.len();
    let digits: String = json[start..]
        .chars()
        .take_while(|c| c.is_ascii_digit())
        .collect();
    digits.parse().expect("parse nats port")
}

pub struct NatsMessage {
    pub reply_to: String,
    pub is_status: bool,
    pub payload_len: usize,
}

pub struct NatsConn {
    reader: BufReader<TcpStream>,
    writer: BufWriterStream,
    next_inbox: u64,
    next_sid: u64,
    line_buf: String,
}

struct BufWriterStream(std::io::BufWriter<TcpStream>);

impl BufWriterStream {
    fn write_all(&mut self, bytes: &[u8]) {
        self.0.write_all(bytes).expect("nats write");
    }

    fn flush(&mut self) {
        self.0.flush().expect("nats flush");
    }
}

impl NatsConn {
    fn connect(port: u16) -> Self {
        let stream = TcpStream::connect(("127.0.0.1", port)).expect("connect nats");
        stream.set_nodelay(true).expect("set TCP_NODELAY");
        stream
            .set_read_timeout(Some(Duration::from_secs(30)))
            .expect("set read timeout");
        let writer_stream = stream.try_clone().expect("clone tcp stream");
        let mut conn = Self {
            reader: BufReader::with_capacity(256 * 1024, stream),
            writer: BufWriterStream(std::io::BufWriter::with_capacity(256 * 1024, writer_stream)),
            next_inbox: 1,
            next_sid: 1,
            line_buf: String::with_capacity(256),
        };
        // Read INFO line.
        conn.read_line();
        assert!(
            conn.line_buf.starts_with("INFO "),
            "expected INFO, got {}",
            conn.line_buf
        );
        conn.writer.write_all(
            b"CONNECT {\"verbose\":false,\"pedantic\":false,\"headers\":true,\"protocol\":1}\r\nPING\r\n",
        );
        conn.writer.flush();
        loop {
            conn.read_line();
            if conn.line_buf.starts_with("PONG") {
                break;
            }
            if conn.line_buf.starts_with("PING") {
                conn.writer.write_all(b"PONG\r\n");
                conn.writer.flush();
            }
        }
        conn
    }

    fn read_line(&mut self) {
        self.line_buf.clear();
        let n = self
            .reader
            .read_line(&mut self.line_buf)
            .expect("nats read_line");
        assert!(n > 0, "unexpected EOF from nats-server");
    }

    pub fn subscribe(&mut self, subject: &str) -> u64 {
        let sid = self.next_sid;
        self.next_sid += 1;
        let cmd = format!("SUB {subject} {sid}\r\n");
        self.writer.write_all(cmd.as_bytes());
        self.writer.flush();
        sid
    }

    pub fn unsubscribe(&mut self, sid: u64) {
        let cmd = format!("UNSUB {sid}\r\n");
        self.writer.write_all(cmd.as_bytes());
        self.writer.flush();
    }

    pub fn publish(&mut self, subject: &str, reply_to: Option<&str>, payload: &[u8]) {
        let cmd = match reply_to {
            Some(reply) => format!("PUB {subject} {reply} {}\r\n", payload.len()),
            None => format!("PUB {subject} {}\r\n", payload.len()),
        };
        self.writer.write_all(cmd.as_bytes());
        self.writer.write_all(payload);
        self.writer.write_all(b"\r\n");
    }

    pub fn flush(&mut self) {
        self.writer.flush();
    }

    pub fn request(&mut self, subject: &str, payload: &[u8]) -> Vec<u8> {
        let inbox = format!("_INBOX.req.{}", self.next_inbox);
        self.next_inbox += 1;
        let sid = self.subscribe(&inbox);
        self.publish(subject, Some(&inbox), payload);
        self.writer.flush();
        let mut body = Vec::new();
        let msg = self.next_message_into(&mut body);
        assert!(!msg.is_status, "unexpected status reply on {subject}");
        self.unsubscribe(sid);
        body
    }

    pub fn request_json(&mut self, subject: &str, json: &str) -> String {
        let bytes = self.request(subject, json.as_bytes());
        let text = String::from_utf8(bytes).expect("utf8 json reply");
        assert!(
            !text.contains("\"error\""),
            "JetStream API error on {subject}: {text}"
        );
        text
    }

    pub fn next_message_into(&mut self, payload: &mut Vec<u8>) -> NatsMessage {
        loop {
            self.read_line();
            let line = self.line_buf.trim_end_matches(['\r', '\n']);
            if line == "PING" {
                self.writer.write_all(b"PONG\r\n");
                self.writer.flush();
                continue;
            }
            if line == "PONG" || line == "+OK" || line.starts_with("INFO ") {
                continue;
            }
            if let Some(rest) = line.strip_prefix("HMSG ") {
                let parts: Vec<&str> = rest.split(' ').collect();
                let (reply_to, hdr_bytes, total_bytes) = match parts.as_slice() {
                    [_subj, _sid, hdr, total] => (
                        String::new(),
                        hdr.parse::<usize>().expect("hdr"),
                        total.parse::<usize>().expect("total"),
                    ),
                    [_subj, _sid, reply, hdr, total] => (
                        (*reply).to_string(),
                        hdr.parse::<usize>().expect("hdr"),
                        total.parse::<usize>().expect("total"),
                    ),
                    _ => panic!("unexpected HMSG header: {line}"),
                };
                payload.resize(total_bytes, 0);
                self.reader.read_exact(payload).expect("read HMSG payload");
                let mut crlf = [0u8; 2];
                self.reader.read_exact(&mut crlf).expect("read HMSG crlf");
                let is_status = total_bytes == hdr_bytes
                    || payload[..hdr_bytes].windows(6).any(|w| w == b"Status");
                return NatsMessage {
                    reply_to,
                    is_status,
                    payload_len: total_bytes.saturating_sub(hdr_bytes),
                };
            }
            if let Some(rest) = line.strip_prefix("MSG ") {
                let parts: Vec<&str> = rest.split(' ').collect();
                let (reply_to, nbytes) = match parts.as_slice() {
                    [_subj, _sid, len] => (String::new(), len.parse::<usize>().expect("len")),
                    [_subj, _sid, reply, len] => {
                        ((*reply).to_string(), len.parse::<usize>().expect("len"))
                    }
                    _ => panic!("unexpected MSG header: {line}"),
                };
                payload.resize(nbytes, 0);
                self.reader.read_exact(payload).expect("read MSG payload");
                let mut crlf = [0u8; 2];
                self.reader.read_exact(&mut crlf).expect("read MSG crlf");
                return NatsMessage {
                    reply_to,
                    is_status: false,
                    payload_len: nbytes,
                };
            }
            panic!("unexpected NATS protocol line: {line}");
        }
    }
}

pub fn json_u64(json: &str, key: &str) -> u64 {
    let needle = format!("\"{key}\":");
    let start = json
        .find(&needle)
        .unwrap_or_else(|| panic!("missing key {key} in {json}"))
        + needle.len();
    let trimmed = json[start..].trim_start();
    let digits: String = trimmed.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().expect("parse json u64")
}

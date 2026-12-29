// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Disposable local `nats-server` helper shared by integration tests.

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use jetstream_push::TlsConfig;
use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, ExtendedKeyUsagePurpose, IsCa, KeyPair,
    SanType,
};
use tokio::time::{sleep, timeout};

pub struct Broker {
    child: Child,
    pub addr: SocketAddr,
    _dir: tempfile::TempDir,
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Broker {
    pub async fn start_plain() -> Result<(Self, jetstream::Context, stream::Stream)> {
        let dir = tempfile::tempdir()?;
        let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let child = Command::new(bin)
            .args([
                "-js",
                "-a",
                "127.0.0.1",
                "-p",
                &addr.port().to_string(),
                "-sd",
            ])
            .arg(dir.path())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("start disposable nats-server")?;
        let mut broker = Self {
            child,
            addr,
            _dir: dir,
        };
        let client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    broker.child.try_wait()?.is_none(),
                    "nats-server exited during startup"
                );
                if let Ok(c) = async_nats::connect(addr.to_string()).await {
                    return Ok::<_, anyhow::Error>(c);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let js = jetstream::new(client);
        let st = js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.>".into()],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        Ok((broker, js, st))
    }

    #[allow(dead_code)]
    pub async fn start_mtls() -> Result<(Self, TlsConfig, Vec<u8>)> {
        let dir = tempfile::tempdir()?;
        let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;

        let mut ca_params = CertificateParams::default();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca = CertifiedIssuer::self_signed(ca_params, KeyPair::generate()?)?;

        let mut other_ca_params = CertificateParams::default();
        other_ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let other_ca = CertifiedIssuer::self_signed(other_ca_params, KeyPair::generate()?)?;

        let srv_key = KeyPair::generate()?;
        let mut srv_params = CertificateParams::new(vec!["localhost".into()])?;
        srv_params
            .subject_alt_names
            .push(SanType::IpAddress("127.0.0.1".parse()?));
        srv_params
            .extended_key_usages
            .push(ExtendedKeyUsagePurpose::ServerAuth);
        let srv_cert = srv_params.signed_by(&srv_key, &ca)?;

        let cli_key = KeyPair::generate()?;
        let mut cli_params = CertificateParams::new(vec!["client.local".into()])?;
        cli_params
            .extended_key_usages
            .push(ExtendedKeyUsagePurpose::ClientAuth);
        let cli_cert = cli_params.signed_by(&cli_key, &ca)?;

        let ca_path = dir.path().join("ca.pem");
        let srv_cert_path = dir.path().join("srv.pem");
        let srv_key_path = dir.path().join("srv.key");
        std::fs::write(&ca_path, ca.pem())?;
        std::fs::write(&srv_cert_path, srv_cert.pem())?;
        std::fs::write(&srv_key_path, srv_key.serialize_pem())?;

        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let child = Command::new(bin)
            .args([
                "-js",
                "-a",
                "127.0.0.1",
                "-p",
                &addr.port().to_string(),
                "-sd",
            ])
            .arg(dir.path())
            .args(["--tls", "--tlsverify", "--tlscacert"])
            .arg(&ca_path)
            .args(["--tlscert"])
            .arg(&srv_cert_path)
            .args(["--tlskey"])
            .arg(&srv_key_path)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("start disposable mTLS nats-server")?;
        let mut broker = Self {
            child,
            addr,
            _dir: dir,
        };
        timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    broker.child.try_wait()?.is_none(),
                    "mTLS nats-server exited during startup"
                );
                if tokio::net::TcpStream::connect(addr).await.is_ok() {
                    return Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;

        let tls = TlsConfig {
            ca_pem: ca.pem().into_bytes(),
            client_cert_pem: Some(cli_cert.pem().into_bytes()),
            client_key_pem: Some(cli_key.serialize_pem().into_bytes()),
            tls_first: false,
            client_config: None,
        };
        Ok((broker, tls, other_ca.pem().into_bytes()))
    }
}

#[allow(dead_code)]
pub async fn mock_handshake(sock: &mut tokio::net::TcpStream, max_payload: usize) -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let info = format!("INFO {{\"headers\":true,\"max_payload\":{max_payload}}}\r\n");
    sock.write_all(info.as_bytes()).await?;
    let mut buf = [0u8; 4096];
    let mut acc = Vec::new();
    loop {
        let n = sock.read(&mut buf).await?;
        if n == 0 {
            anyhow::bail!("client disconnected during mock handshake");
        }
        acc.extend_from_slice(&buf[..n]);
        if acc.windows(6).any(|w| w == b"PING\r\n") {
            sock.write_all(b"PONG\r\n").await?;
            return Ok(());
        }
    }
}

#[allow(dead_code)]
pub async fn read_hpub_replies(
    sock: &mut tokio::net::TcpStream,
    expected: usize,
) -> Result<Vec<Vec<u8>>> {
    use tokio::io::AsyncReadExt;
    let mut replies = Vec::with_capacity(expected);
    let mut buf = [0u8; 4096];
    let mut acc = Vec::new();
    while replies.len() < expected {
        let n = sock.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        acc.extend_from_slice(&buf[..n]);
        let mut cursor = 0;
        while let Some(pos) = acc[cursor..].windows(2).position(|w| w == b"\r\n") {
            let line = &acc[cursor..cursor + pos];
            if line.starts_with(b"HPUB ") {
                let parts: Vec<&[u8]> = line.split(|&b| b == b' ').collect();
                replies.push(parts[2].to_vec());
            }
            cursor += pos + 2;
        }
        acc.drain(..cursor);
    }
    Ok(replies)
}

#[allow(dead_code)]
pub async fn send_ack(sock: &mut tokio::net::TcpStream, reply: &[u8], seq: u64) -> Result<()> {
    use tokio::io::AsyncWriteExt;
    let body = format!("{{\"stream\":\"metrics\",\"seq\":{seq}}}");
    let msg = format!(
        "MSG {} 1 {}\r\n{}\r\n",
        std::str::from_utf8(reply)?,
        body.len(),
        body
    );
    sock.write_all(msg.as_bytes()).await?;
    Ok(())
}

// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::peer;
use anyhow::{Context, Result, bail, ensure};
use async_nats::jetstream::{self, stream};
use std::{
    env,
    fmt::Write,
    fs,
    net::{SocketAddr, TcpListener},
    path::Path,
    process::{Child, Command, Stdio},
    time::Duration,
};
use tokio::time::{sleep, timeout};
pub struct Process(Child);
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Process {
    fn start(cmd: &mut Command, dir: &Path) -> Result<Self> {
        // Keep both tools independent of user configuration and credentials.
        Ok(Self(
            cmd.env_clear()
                .env("PATH", env::var_os("PATH").context("PATH unset")?)
                .env("HOME", dir)
                .current_dir(dir)
                .stdin(Stdio::null())
                .spawn()?,
        ))
    }

    pub fn check(&mut self) -> Result<()> {
        if let Some(status) = self.0.try_wait()? {
            bail!("child exited: {status}");
        }
        Ok(())
    }
}

pub async fn broker(dir: &Path, name: &str) -> Result<(Process, SocketAddr, stream::Stream)> {
    let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
    let bin = env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
    let bin = if Path::new(&bin).components().count() > 1 {
        fs::canonicalize(bin)?
    } else {
        bin.into()
    };
    let mut child = Process::start(
        Command::new(bin)
            .args([
                "-js",
                "-a",
                "127.0.0.1",
                "-p",
                &addr.port().to_string(),
                "-sd",
                "data",
            ])
            .stderr(Stdio::null()),
        dir,
    )
    .context("launch nats-server")?;
    let client = timeout(Duration::from_secs(5), async {
        loop {
            child.check()?;
            if let Ok(c) = async_nats::connect(addr.to_string()).await {
                return Ok::<_, anyhow::Error>(c);
            }
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .context("start loopback JetStream")??;
    let stream = jetstream::new(client)
        .create_stream(stream::Config {
            name: name.into(),
            subjects: vec![format!("{name}.>")],
            storage: stream::StorageType::File,
            num_replicas: 1,
            ..Default::default()
        })
        .await?;
    Ok((child, addr, stream))
}

pub fn collector(
    bin: &Path,
    dir: &Path,
    peers: &[peer::Peer],
    nats: SocketAddr,
    shards: usize,
) -> Result<Process> {
    // Each shard is a single-worker FIFO JetStream output. Targets are pinned
    // statically to capture-(i % shards) to preserve strict per-device ordering.
    let mut config =
        String::from("tls-ca: ca.pem\ntimeout: 10s\ntarget-buffer-size: 1024\ntargets:\n");
    for (id, p) in peers.iter().enumerate() {
        let shard = id % shards;
        writeln!(
            config,
            "  device-{id}:\n    address: '{}'\n    buffer-size: 1024\n    outputs:\n      - capture-{shard}",
            p.addr
        )?;
    }
    writeln!(
        config,
        r#"subscriptions:
  octets:
    paths:
      - 'openconfig:/interfaces/interface[name=*]/state/counters/in-octets'
    mode: stream
    stream-mode: sample
    sample-interval: 1s
    encoding: proto
outputs:"#
    )?;
    for s in 0..shards {
        writeln!(
            config,
            r#"  capture-{s}:
    type: jetstream
    address: '{nats}'
    stream: telemetry
    subject-format: target.subscription
    format: proto
    num-workers: 1
    buffer-size: 1024"#
        )?;
    }
    fs::write(dir.join("gnmic.yaml"), config)?;
    Process::start(
        Command::new(bin).args(["--config", "gnmic.yaml", "subscribe"]),
        dir,
    )
    .context("launch gnmic subscribe")
}

pub async fn await_count(
    stream: &mut stream::Stream,
    nats: &mut Process,
    gnmic: &mut Process,
    expected: u64,
) -> Result<()> {
    let mut seen = 0;
    timeout(Duration::from_secs(25), async {
        loop {
            nats.check()?;
            gnmic.check()?;
            seen = stream.info().await?.state.messages;
            ensure!(
                seen <= expected,
                "extra messages: saw {seen}, expected {expected}"
            );
            if seen == expected {
                return Ok(());
            }
            sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .with_context(|| format!("saw {seen} of {expected} messages"))?
}

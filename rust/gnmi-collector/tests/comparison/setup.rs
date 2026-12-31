// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::{Load, Window, peer, process};
use anyhow::{Context, Result, ensure};
use std::{
    fs,
    net::SocketAddr,
    path::Path,
    time::{Duration, Instant, SystemTime},
};
use tokio::sync::watch;
use tonic::transport::Identity;

pub struct Setup {
    pub peers: Vec<peer::Peer>,
    pub ca: Vec<u8>,
    pub addr: SocketAddr,
    pub stream: async_nats::jetstream::stream::Stream,
    pub broker: process::Process,
    pub dir: tempfile::TempDir,
    go: watch::Sender<Option<Instant>>,
}
impl Setup {
    pub async fn new(load: Load, name: &str) -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let (broker, addr, stream) = process::broker(dir.path(), name).await?;
        let mut ca = rcgen::CertificateParams::default();
        ca.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
        ca.distinguished_name
            .push(rcgen::DnType::CommonName, "Synthetic CA");
        ca.key_usages = vec![rcgen::KeyUsagePurpose::KeyCertSign];
        let ca_key = rcgen::KeyPair::generate()?;
        let cert = ca.self_signed(&ca_key)?;
        fs::write(dir.path().join("ca.pem"), cert.pem())?;
        let der = cert.der().to_vec();
        let issuer = rcgen::Issuer::new(ca, ca_key);
        let key = rcgen::KeyPair::generate()?;
        let leaf = rcgen::CertificateParams::new(vec!["127.0.0.1".into(), "localhost".into()])?
            .signed_by(&key, &issuer)?;
        let identity = Identity::from_pem(leaf.pem(), key.serialize_pem());
        let (go, start) = watch::channel(None);
        let mut peers = Vec::new();
        for id in 0..load.devices {
            peers.push(
                peer::start(
                    id,
                    identity.clone(),
                    load.ports,
                    load.rounds,
                    load.updates_per_notif,
                    start.clone(),
                )
                .await?,
            );
        }
        Ok(Self {
            peers,
            ca: der,
            addr,
            stream,
            broker,
            dir,
            go,
        })
    }
    pub fn start(&self) -> Result<SystemTime> {
        let offset = Duration::from_millis(150);
        let epoch = Instant::now() + offset;
        let wall = SystemTime::now() + offset;
        self.go.send(Some(epoch))?;
        Ok(wall)
    }

    pub async fn reference(&mut self, load: Load, bin: &Path) -> Result<Window> {
        let started = SystemTime::now();
        let mut client =
            process::collector(bin, self.dir.path(), &self.peers, self.addr, load.workers)?;
        let initial = 2 * load.devices as u64;
        process::await_count(&mut self.stream, &mut self.broker, &mut client, initial)
            .await
            .context("gNMIc initial snapshots and synchronization")?;
        let snapshot_done = SystemTime::now();
        let epoch = self.start()?;
        let total =
            initial + (load.devices * load.rounds * (load.ports / load.updates_per_notif)) as u64;
        process::await_count(&mut self.stream, &mut self.broker, &mut client, total).await?;
        client.check()?;
        ensure!(
            self.stream.info().await?.state.messages == total,
            "gNMIc message count changed"
        );
        let finished = SystemTime::now();
        Ok(Window {
            started,
            snapshot_done,
            epoch,
            finished,
        })
    }
}

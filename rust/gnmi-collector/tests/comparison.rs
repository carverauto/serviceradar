// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Compare the same loopback workload at the durable broker boundary.
//! External gNMIc is opt-in and runs in a disposable directory.

#[path = "comparison/peer.rs"]
mod peer;
#[path = "comparison/process.rs"]
mod process;
#[path = "comparison/setup.rs"]
mod setup;
#[path = "comparison/verify.rs"]
mod verify;

use anyhow::{Context, Result, bail, ensure};
use futures::future::try_join_all;
use jetstream_push::{Publisher, PublisherConfig};
use serviceradar_gnmi_collector::{
    Event, Profile, SessionConfig, Subscription,
    batch::{BatchConfig, Route},
};
use setup::Setup;
use std::{
    env, fs,
    net::SocketAddr,
    time::{Duration, SystemTime},
};
use tokio::{runtime::Builder, sync::mpsc, task::JoinSet, time::timeout};

#[derive(Clone, Copy, Debug)]
struct Load {
    devices: usize,
    workers: usize,
    ports: usize,
    rounds: usize,
    updates_per_notif: usize,
    points: usize,
    flush_ms: usize,
}

impl Load {
    fn parse(s: &str) -> Result<Self> {
        let values = s
            .split(',')
            .map(str::parse::<usize>)
            .collect::<Result<Vec<_>, _>>()?;
        let [
            devices,
            workers,
            ports,
            rounds,
            updates_per_notif,
            points,
            flush_ms,
        ] = values[..]
        else {
            bail!("GNMI_LOAD needs devices,workers,ports,rounds,updates_per_notif,points,flush_ms");
        };
        ensure!(
            (1..=512).contains(&devices)
                && (1..=devices.min(32)).contains(&workers)
                && (1..=128).contains(&ports)
                && (1..=30).contains(&rounds)
                && updates_per_notif > 0
                && ports.is_multiple_of(updates_per_notif)
                && (1..=256).contains(&points)
                && (1..=500).contains(&flush_ms),
            "out of bounds or updates_per_notif does not divide ports"
        );
        Ok(Self {
            devices,
            workers,
            ports,
            rounds,
            updates_per_notif,
            points,
            flush_ms,
        })
    }
}

async fn collect(
    id: usize,
    addr: SocketAddr,
    ca: &[u8],
    load: Load,
    publisher: &Publisher,
    ready: mpsc::Sender<()>,
) -> Result<u64> {
    let mut roots = rustls::RootCertStore::empty();
    roots.add(ca.to_vec().into())?;
    let cfg = SessionConfig {
        profile: Profile {
            batch: BatchConfig {
                max_points: load.points,
                max_age: Duration::from_millis(load.flush_ms as u64),
                ..Default::default()
            },
            ..Profile::in_octets_only()
        },
        ..Default::default()
    };
    let route =
        Route::new("test", "reader", &format!("device-{id}")).map_err(anyhow::Error::msg)?;
    let mut sub = Subscription::open_with_config(
        addr,
        "localhost",
        roots,
        Duration::from_secs(1),
        route,
        cfg,
    )
    .await?;
    ensure!(
        matches!(
            sub.step(publisher, "metrics").await?,
            Event::Stored { points: 1, .. }
        ),
        "device-{id}: missing initial confirmed point"
    );
    ensure!(
        matches!(sub.step(publisher, "metrics").await?, Event::Synchronized),
        "device-{id}: expected sync after snapshot"
    );
    ready.send(()).await?;
    drop(ready);
    let mut messages = 1;
    let mut remaining = load.ports * load.rounds;
    while remaining > 0 {
        match sub.step(publisher, "metrics").await? {
            Event::Stored { points, .. } if (1..=remaining).contains(&points) => {
                remaining -= points;
                messages += 1;
            }
            event => bail!("device-{id}: unexpected event {event:?}"),
        }
    }
    Ok(messages)
}

async fn native(setup: &mut Setup, load: Load) -> Result<SystemTime> {
    let (ready, mut signals) = mpsc::channel(load.devices);
    let mut workers = JoinSet::new();
    for index in 0..load.workers {
        let ready = ready.clone();
        let addr = setup.addr;
        let ca = setup.ca.clone();
        let peers = setup
            .peers
            .iter()
            .enumerate()
            .skip(index)
            .step_by(load.workers)
            .map(|(i, p)| (i, p.addr))
            .collect::<Vec<_>>();
        workers.spawn_blocking(move || -> Result<u64> {
            Builder::new_current_thread()
                .enable_all()
                .build()?
                .block_on(timeout_worker(async {
                    let publisher = Publisher::connect(PublisherConfig::plain(addr))
                        .await
                        .map_err(anyhow::Error::msg)?;
                    let counts =
                        try_join_all(peers.into_iter().map(|(i, peer)| {
                            collect(i, peer, &ca, load, &publisher, ready.clone())
                        }))
                        .await?;
                    Ok(counts.into_iter().sum())
                }))
        });
    }
    drop(ready);
    for _ in 0..load.devices {
        tokio::select! {
            Some(result) = workers.join_next()=> {
                result??;
                bail!("worker stopped before the first burst")
            }
            ready=signals.recv()=>{ready.context("worker failed during setup")?;}
        }
    }
    ensure!(
        setup.stream.info().await?.state.messages == load.devices as u64,
        "each target needs a confirmed snapshot"
    );
    let epoch = setup.start()?;
    let mut confirmed = 0;
    while let Some(done) = workers.join_next().await {
        confirmed += done??;
    }
    ensure!(
        setup.stream.info().await?.state.messages == confirmed,
        "stored count differs from publisher receipts"
    );
    Ok(epoch)
}

async fn timeout_worker(f: impl Future<Output = Result<u64>>) -> Result<u64> {
    timeout(Duration::from_secs(75), f)
        .await
        .context("worker deadline")?
}

async fn compare() -> Result<()> {
    let reference = env::var_os("GNMIC_BIN").map(fs::canonicalize).transpose()?;
    let scenarios = match env::var("GNMI_LOAD") {
        Ok(s) => vec![Load::parse(&s)?],
        Err(env::VarError::NotPresent) => vec![
            Load::parse("4,2,8,2,1,1,5")?,
            Load::parse("4,2,8,2,1,8,5")?,
            Load::parse("4,2,8,2,8,8,5")?,
        ],
        Err(e) => return Err(e.into()),
    };
    for load in scenarios {
        println!("{load:?}");
        {
            let mut setup = Setup::new(load, "metrics").await?;
            let epoch = native(&mut setup, load).await?;
            setup.broker.check()?;
            verify::stored(&mut setup.stream, load, epoch, false).await?;
        }
        if let Some(bin) = reference.as_ref() {
            let mut setup = Setup::new(load, "telemetry").await?;
            let epoch = setup.reference(load, bin).await?;
            verify::stored(&mut setup.stream, load, epoch, true).await?;
        }
    }
    Ok(())
}

#[tokio::test]
async fn compare_confirmed_counter_streams() -> Result<()> {
    rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .map_err(|_| anyhow::anyhow!("install TLS provider"))?;
    timeout(Duration::from_secs(210), compare())
        .await
        .context("comparison deadline")?
}

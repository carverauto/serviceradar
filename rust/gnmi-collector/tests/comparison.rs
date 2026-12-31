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
}

#[derive(Clone, Copy, Debug)]
struct Window {
    started: SystemTime,
    snapshot_done: SystemTime,
    epoch: SystemTime,
    finished: SystemTime,
}

const WORKER_TIMEOUT: Duration = Duration::from_secs(75);

const SCENARIOS: [Load; 3] = [
    Load {
        devices: 4,
        workers: 2,
        ports: 8,
        rounds: 2,
        updates_per_notif: 1,
        points: 1,
    },
    Load {
        devices: 4,
        workers: 2,
        ports: 8,
        rounds: 2,
        updates_per_notif: 1,
        points: 8,
    },
    Load {
        devices: 4,
        workers: 2,
        ports: 8,
        rounds: 2,
        updates_per_notif: 8,
        points: 8,
    },
];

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
                // Each burst fills whole batches. Age cannot fire before the
                // worker deadline, so even single-update frames must coalesce.
                max_age: WORKER_TIMEOUT,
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
            Event::Stored { points, .. } if points == load.points && points <= remaining => {
                remaining -= points;
                messages += 1;
            }
            event => bail!(
                "device-{id}: expected {}-point batch, got {event:?}",
                load.points
            ),
        }
    }
    Ok(messages)
}

async fn native(setup: &mut Setup, load: Load) -> Result<Window> {
    let started = SystemTime::now();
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
    let snapshot_done = SystemTime::now();
    let epoch = setup.start()?;
    let mut confirmed = 0;
    while let Some(done) = workers.join_next().await {
        confirmed += done??;
    }
    ensure!(
        setup.stream.info().await?.state.messages == confirmed,
        "stored count differs from publisher receipts"
    );
    let finished = SystemTime::now();
    Ok(Window {
        started,
        snapshot_done,
        epoch,
        finished,
    })
}

async fn timeout_worker(f: impl Future<Output = Result<u64>>) -> Result<u64> {
    timeout(WORKER_TIMEOUT, f)
        .await
        .context("worker deadline")?
}

async fn compare() -> Result<()> {
    let reference = env::var_os("GNMIC_BIN").map(fs::canonicalize).transpose()?;
    for load in SCENARIOS {
        println!("{load:?}");
        {
            let mut setup = Setup::new(load, "metrics").await?;
            let window = native(&mut setup, load).await?;
            setup.broker.check()?;
            verify::stored(&mut setup.stream, load, window, false).await?;
        }
        if let Some(bin) = reference.as_ref() {
            let mut setup = Setup::new(load, "telemetry").await?;
            let window = setup.reference(load, bin).await?;
            verify::stored(&mut setup.stream, load, window, true).await?;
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

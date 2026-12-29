// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! First transport comparison. Run explicitly with --release on a Linux host
//! that permits io_uring. Measure only the collector thread, excluding startup.

use super::*;
use serviceradar_gnmi_collector::transport::Backend;
use std::time::Instant;

fn cpu_ns() -> Result<u64> {
    let mut t = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: t is writable for the duration of the clock_gettime call.
    if unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut t) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(t.tv_sec as u64 * 1_000_000_000 + t.tv_nsec as u64)
}

const WARM: usize = 500;
const COUNT: usize = 5_000;

async fn measure(backend: Backend, target: &peer::Peer) -> Result<()> {
    let (_broker, js, mut stream) = Broker::start().await?;
    let transport = Transport::for_comparison(backend)?;
    let active = transport.active_backend();
    ensure!(active == backend, "transport fell back");
    let mut sub = open(target, transport.clone(), "localhost").await?;
    let mut latencies = Vec::with_capacity(COUNT);
    for n in 1..=WARM {
        let Event::Stored { sequence, .. } = sub.step(&js, "metrics").await? else {
            anyhow::bail!("missing warmup sample")
        };
        ensure!(sequence == n as u64);
        if n == 1 {
            ensure!(matches!(
                sub.step(&js, "metrics").await?,
                Event::Synchronized
            ));
        }
    }
    let initial_copies = transport.copied_bytes();
    let initial_allocs = allocations::count();
    let start = Instant::now();
    let cpu = cpu_ns()?;
    for n in 1..=COUNT {
        let Event::Stored { sequence, latency } = sub.step(&js, "metrics").await? else {
            anyhow::bail!("missing sample")
        };
        ensure!(sequence == (WARM + n) as u64);
        latencies.push(latency.as_nanos());
    }
    let ns_per_point = (cpu_ns()? - cpu) / COUNT as u64;
    let elapsed = start.elapsed();
    let allocs = allocations::count() - initial_allocs;
    let copies = transport.copied_bytes() - initial_copies;
    if active == Backend::Uring {
        ensure!(copies > 0, "no ring activity after warmup");
    }
    let total = (COUNT + WARM) as u64;
    ensure!(stream.info().await?.state.messages == total);
    let last = stream.get_raw_message(total).await?;
    let batch = MetricBatch::decode(last.payload)?;
    ensure!(batch.metrics[0].points[0].raw_value == (9_007_199_254_740_992 + total).to_string());
    latencies.sort_unstable();
    println!(
        "adapter={active:?} count={COUNT} cpu_ns={ns_per_point} allocs_per_point={:.2} adapter_copy_bytes_per_point={:.2} points_s={:.0} p50_ns={} p99_ns={}",
        allocs as f64 / COUNT as f64,
        copies as f64 / COUNT as f64,
        COUNT as f64 / elapsed.as_secs_f64(),
        latencies[COUNT / 2 - 1],
        latencies[COUNT * 99 / 100 - 1]
    );
    Ok(())
}

#[test]
#[ignore = "paired Linux transport benchmark, requires io_uring"]
fn paired_transports() -> Result<()> {
    install_aws_lc();
    // Keep the synthetic target off the measured worker and reuse one certificate.
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let (stop, done) = tokio::sync::oneshot::channel::<()>();
    let server = std::thread::spawn(move || -> Result<()> {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?
            .block_on(async {
                let peer = peer::start(COUNT + WARM).await?;
                tx.send(peer)
                    .map_err(|_| anyhow::anyhow!("benchmark stopped"))?;
                let _ = done.await;
                Ok(())
            })
    });
    let target = rx.recv_timeout(Duration::from_secs(10))?;
    let mut order = [Backend::Portable, Backend::Uring];
    for _ in 0..5 {
        for backend in order {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()?
                .block_on(async {
                    timeout(Duration::from_secs(60), measure(backend, &target)).await?
                })?;
        }
        order.reverse();
    }
    drop(target);
    drop(stop);
    server.join().expect("server thread")
}

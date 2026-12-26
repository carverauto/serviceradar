//! Receives trap datagrams and hands each decoded trap to a publisher.

use crate::build_message;
use crate::decoder::Trap;
use anyhow::Result;
use log::{info, warn};
use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::net::UdpSocket;

/// Larger than any UDP payload, so a datagram is never cut.
const BUFFER_BYTES: usize = 65_535;

const REPORT_INTERVAL: Duration = Duration::from_secs(30);

/// Totals since start. Every received datagram ends as malformed, published or
/// failed.
#[derive(Default)]
pub struct Counters {
    received: AtomicU64,
    malformed: AtomicU64,
    published: AtomicU64,
    failed: AtomicU64,
}

impl Counters {
    /// Logs the totals at a fixed interval, as the flow collector does.
    pub async fn report(&self) {
        let mut ticker = tokio::time::interval(REPORT_INTERVAL);
        loop {
            ticker.tick().await;
            info!("SNMP traps: {self}");
        }
    }
}

impl fmt::Display for Counters {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "received: {}, malformed: {}, published: {}, failed: {}",
            self.received.load(Ordering::Relaxed),
            self.malformed.load(Ordering::Relaxed),
            self.published.load(Ordering::Relaxed),
            self.failed.load(Ordering::Relaxed),
        )
    }
}

fn count(counter: &AtomicU64) {
    counter.fetch_add(1, Ordering::Relaxed);
}

/// Receives until the socket fails. A datagram that cannot be decoded or
/// published is counted and reception continues.
pub async fn run(
    socket: &UdpSocket,
    counters: &Counters,
    publish: impl AsyncFn(Vec<u8>) -> Result<()>,
) -> Result<()> {
    let mut buffer = vec![0_u8; BUFFER_BYTES];
    loop {
        let (length, source) = socket.recv_from(&mut buffer).await?;
        count(&counters.received);
        let trap = match Trap::decode(&buffer[..length]) {
            Ok(trap) => trap,
            Err(e) => {
                count(&counters.malformed);
                warn!("Failed to decode SNMP trap from {source}: {e}");
                continue;
            }
        };
        let outcome = match serde_json::to_vec(&build_message(&trap, source)) {
            Ok(payload) => publish(payload).await,
            Err(e) => Err(e.into()),
        };
        match outcome {
            Ok(()) => count(&counters.published),
            Err(e) => {
                count(&counters.failed);
                warn!("Failed to publish trap: {e:#}");
            }
        }
    }
}

#[cfg(test)]
mod tests;

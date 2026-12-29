// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Resolve the SRQL test fixture before the administrative connections.
//! Only DNS is repeatable here. No connection, lock or SQL is retried.

use std::io;
use std::net::{IpAddr, SocketAddr};
use std::time::Duration;
use tokio::net::lookup_host;
use tokio_postgres::{config::Host, Config};

pub(super) async fn resolve(config: &mut Config) -> io::Result<()> {
    resolve_with(config, Duration::from_millis(250), async |name, port| {
        let addresses = lookup_host((name, port)).await?;
        single_address(addresses)
    })
    .await
}

// Keep the driver's normal failover for names with multiple answers.
pub(super) fn single_address(
    mut addresses: impl Iterator<Item = SocketAddr>,
) -> io::Result<Option<IpAddr>> {
    let first = addresses
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "fixture host has no address"))?;
    Ok(addresses.next().is_none().then_some(first.ip()))
}

pub(super) async fn resolve_with(
    config: &mut Config,
    delay: Duration,
    mut lookup: impl AsyncFnMut(&str, u16) -> io::Result<Option<IpAddr>>,
) -> io::Result<()> {
    let [Host::Tcp(host)] = config.get_hosts() else {
        return Ok(());
    };
    if !config.get_hostaddrs().is_empty() || host.parse::<IpAddr>().is_ok() {
        return Ok(());
    }

    let port = config.get_ports().first().copied().unwrap_or(5432);
    let mut answer = lookup(host, port).await;
    for wait in [delay, delay * 2] {
        if answer.is_ok() {
            break;
        }
        tokio::time::sleep(wait).await;
        answer = lookup(host, port).await;
    }
    if let Some(ip) = answer? {
        // hostaddr selects the TCP peer. The original host is still used for TLS.
        config.hostaddr(ip);
    }
    Ok(())
}

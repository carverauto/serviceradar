// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Resolve PostgreSQL fixture hosts before opening administrative connections.
//! Only DNS is repeatable here. No connection, lock or SQL is retried.

use std::io;
use std::net::IpAddr;
use std::time::Duration;
use tokio::net::lookup_host;
use tokio_postgres::{config::Host, Config};

/// Resolve a single-host TCP fixture once for all connection attempts, preserving
/// the original hostname for TLS. Literal, explicit and multi-host settings
/// retain the driver's normal behavior.
pub async fn resolve(config: &mut Config) -> io::Result<()> {
    resolve_with(config, Duration::from_millis(250), async |name, port| {
        Ok(lookup_host((name, port))
            .await?
            .map(|addr| addr.ip())
            .collect())
    })
    .await
}

/// Apply the fixture lookup policy with an injected resolver and initial delay.
/// Stage all unique addresses before altering the configuration.
pub async fn resolve_with(
    config: &mut Config,
    delay: Duration,
    mut lookup: impl AsyncFnMut(&str, u16) -> io::Result<Vec<IpAddr>>,
) -> io::Result<()> {
    let [Host::Tcp(host)] = config.get_hosts() else {
        return Ok(());
    };
    if !config.get_hostaddrs().is_empty()
        || config.get_ports().len() > 1
        || host.parse::<IpAddr>().is_ok()
    {
        return Ok(());
    }

    let host = host.clone();
    let port = config.get_ports().first().copied().unwrap_or(5432);
    let mut answer = lookup_non_empty(&mut lookup, &host, port).await;
    for wait in [delay, delay * 2] {
        if answer.is_ok() {
            break;
        }
        tokio::time::sleep(wait).await;
        answer = lookup_non_empty(&mut lookup, &host, port).await;
    }

    let mut addresses = Vec::new();
    for ip in answer? {
        if !addresses.contains(&ip) {
            addresses.push(ip);
        }
    }
    for (index, ip) in addresses.into_iter().enumerate() {
        if index > 0 {
            config.host(&host);
        }
        config.hostaddr(ip);
    }
    Ok(())
}

async fn lookup_non_empty(
    lookup: &mut impl AsyncFnMut(&str, u16) -> io::Result<Vec<IpAddr>>,
    host: &str,
    port: u16,
) -> io::Result<Vec<IpAddr>> {
    let addresses = lookup(host, port).await?;
    if addresses.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "fixture host has no address",
        ));
    }
    Ok(addresses)
}

// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

#[path = "support/fixture_dns.rs"]
mod fixture_dns;

use fixture_dns::{resolve, resolve_with, single_address};
use hegel::{generators as gs, TestCase};
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::time::Duration;
use tokio_postgres::{config::Host, Config};

const NAME: &str = "db.example.test";
const IP: IpAddr = IpAddr::V4(Ipv4Addr::new(192, 0, 2, 17));

#[hegel::test]
fn lookup_stops_at_the_first_success_or_the_third_error(tc: TestCase) {
    let failures = tc.draw(gs::integers::<u8>().max_value(5));
    let port = tc.draw(gs::integers::<u16>().min_value(1));
    let mut config = Config::new();
    config.host(NAME).port(port);
    let mut calls = 0;
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    let result = rt.block_on(resolve_with(
        &mut config,
        Duration::ZERO,
        async |host, service| {
            calls += 1;
            assert_eq!((host, service), (NAME, port));
            if calls <= failures {
                Err(io::Error::other(format!("lookup {calls}")))
            } else {
                Ok(Some(IP))
            }
        },
    ));

    assert_eq!(calls, (failures + 1).min(3));
    assert!(matches!(config.get_hosts(), [Host::Tcp(name)] if name == NAME));
    assert_eq!(config.get_ports(), &[port]);
    if failures < 3 {
        result.unwrap();
        assert_eq!(config.get_hostaddrs(), &[IP]);
    } else {
        assert_eq!(result.unwrap_err().to_string(), "lookup 3");
        assert!(config.get_hostaddrs().is_empty());
    }
}

#[tokio::test]
async fn literals_explicit_addresses_and_multi_host_configs_do_not_need_dns() {
    let mut literal = Config::new();
    literal.host("192.0.2.43");
    let mut explicit = Config::new();
    explicit.host(NAME).hostaddr(IP);
    let mut multiple = Config::new();
    multiple.host(NAME).host("other.example.test");

    for config in [&mut literal, &mut explicit, &mut multiple] {
        resolve_with(config, Duration::ZERO, async |_, _| {
            panic!("unexpected lookup")
        })
        .await
        .unwrap();
    }
    resolve(&mut literal).await.unwrap();
    assert!(literal.get_hostaddrs().is_empty());
    assert_eq!(explicit.get_hostaddrs(), &[IP]);
    assert!(multiple.get_hostaddrs().is_empty());
}

#[tokio::test]
async fn multiple_answers_leave_address_selection_to_postgres() {
    let mut config = Config::new();
    config.host(NAME);
    let addresses = [
        SocketAddr::new(IP, 5432),
        "[2001:db8::2]:5432".parse().unwrap(),
    ];
    assert_eq!(
        single_address(addresses[..1].iter().copied()).unwrap(),
        Some(IP)
    );
    assert_eq!(
        single_address(std::iter::empty()).unwrap_err().kind(),
        io::ErrorKind::NotFound
    );
    let mut calls = 0;
    resolve_with(&mut config, Duration::ZERO, async |_, port| {
        calls += 1;
        assert_eq!(port, 5432);
        single_address(addresses.into_iter())
    })
    .await
    .unwrap();
    assert_eq!(calls, 1);
    assert!(config.get_hostaddrs().is_empty());
}

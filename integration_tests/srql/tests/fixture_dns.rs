// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use hegel::{generators as gs, TestCase};
use serviceradar_integration_db::fixture_dns::{resolve, resolve_with};
use std::error::Error as _;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpListener;
use tokio_postgres::{
    config::Host,
    tls::{MakeTlsConnect, NoTlsStream},
    Config, NoTls,
};

const NAME: &str = "db.example.test";
const IP: IpAddr = IpAddr::V4(Ipv4Addr::new(192, 0, 2, 17));
const ANSWERS: [IpAddr; 3] = [
    IP,
    IpAddr::V6(Ipv6Addr::new(0x2001, 0x0db8, 0, 0, 0, 0, 0, 2)),
    IpAddr::V4(Ipv4Addr::new(198, 51, 100, 9)),
];

struct RecordingTls {
    domains: Arc<Mutex<Vec<String>>>,
}

impl<S> MakeTlsConnect<S> for RecordingTls {
    type Stream = NoTlsStream;
    type TlsConnect = NoTls;
    type Error = io::Error;

    fn make_tls_connect(&mut self, domain: &str) -> Result<Self::TlsConnect, Self::Error> {
        self.domains.lock().unwrap().push(domain.to_string());
        Err(io::Error::other("stop after TLS hostname check"))
    }
}

#[hegel::test]
fn lookup_stops_at_the_first_success_or_the_third_error(tc: TestCase) {
    let failures = tc.draw(gs::integers::<u8>().max_value(5));
    let port = tc.draw(gs::integers::<u16>().min_value(1));
    let answer_count = tc.draw(gs::integers::<usize>().min_value(1).max_value(3));
    let expected_addrs = &ANSWERS[..answer_count];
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
                Ok(expected_addrs.to_vec())
            }
        },
    ));

    assert_eq!(calls, (failures + 1).min(3));
    assert_eq!(config.get_ports(), &[port]);
    if failures < 3 {
        result.unwrap();
        let expected_hosts = vec![Host::Tcp(NAME.to_string()); answer_count];
        assert_eq!(config.get_hosts(), expected_hosts.as_slice());
        assert_eq!(config.get_hostaddrs(), expected_addrs);
    } else {
        assert_eq!(result.unwrap_err().to_string(), "lookup 3");
        assert!(matches!(config.get_hosts(), [Host::Tcp(name)] if name == NAME));
        assert!(config.get_hostaddrs().is_empty());
    }
}

#[tokio::test]
async fn literals_explicit_addresses_and_multi_host_configs_do_not_need_dns() {
    let mut ipv4_literal = Config::new();
    ipv4_literal.host("192.0.2.43");
    let mut ipv6_literal = Config::new();
    ipv6_literal.host("2001:db8::1");
    let mut explicit = Config::new();
    explicit.host(NAME).hostaddr(IP);
    let mut multiple = Config::new();
    multiple.host(NAME).host("other.example.test");
    let mut multi_port = Config::new();
    multi_port.host(NAME).port(5432).port(5433);

    for config in [
        &mut ipv4_literal,
        &mut ipv6_literal,
        &mut explicit,
        &mut multiple,
        &mut multi_port,
    ] {
        resolve_with(config, Duration::ZERO, async |_, _| {
            panic!("unexpected lookup")
        })
        .await
        .unwrap();
    }
    #[cfg(unix)]
    {
        let mut unix_socket = Config::new();
        unix_socket.host("/var/run/postgresql");
        resolve_with(&mut unix_socket, Duration::ZERO, async |_, _| {
            panic!("unexpected lookup")
        })
        .await
        .unwrap();
        assert!(unix_socket.get_hostaddrs().is_empty());
    }

    resolve(&mut ipv4_literal).await.unwrap();
    resolve(&mut ipv6_literal).await.unwrap();
    assert!(ipv4_literal.get_hostaddrs().is_empty());
    assert!(ipv6_literal.get_hostaddrs().is_empty());
    assert_eq!(explicit.get_hostaddrs(), &[IP]);
    assert!(multiple.get_hostaddrs().is_empty());
    assert!(multi_port.get_hostaddrs().is_empty());
}

#[tokio::test]
async fn empty_lookup_retries_within_budget_and_fails_not_found() {
    let mut config = Config::new();
    config.host(NAME);
    let mut calls = 0;
    let err = resolve_with(&mut config, Duration::ZERO, async |_, port| {
        calls += 1;
        assert_eq!(port, 5432);
        Ok(Vec::new())
    })
    .await
    .unwrap_err();
    assert_eq!(calls, 3);
    assert_eq!(err.kind(), io::ErrorKind::NotFound);
    assert!(config.get_hostaddrs().is_empty());
}

#[tokio::test]
async fn multiple_answers_carry_all_addresses_for_failover_and_tls() {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let accept = tokio::spawn(async move { listener.accept().await });

    let mut config = Config::new();
    config
        .host(NAME)
        .port(port)
        .connect_timeout(Duration::from_secs(2));

    let ipv6_loopback = IpAddr::V6(Ipv6Addr::LOCALHOST);
    let ipv4_loopback = IpAddr::V4(Ipv4Addr::LOCALHOST);
    let mut calls = 0;
    resolve_with(&mut config, Duration::ZERO, async |host, service| {
        calls += 1;
        assert_eq!((host, service), (NAME, port));
        if calls < 3 {
            Err(io::Error::other(format!("lookup {calls}")))
        } else {
            Ok(vec![ipv6_loopback, ipv4_loopback, ipv4_loopback])
        }
    })
    .await
    .unwrap();

    assert_eq!(calls, 3);
    assert_eq!(
        config.get_hosts(),
        &[Host::Tcp(NAME.to_string()), Host::Tcp(NAME.to_string())]
    );
    assert_eq!(config.get_hostaddrs(), &[ipv6_loopback, ipv4_loopback]);
    assert_eq!(config.get_ports(), &[port]);

    let domains = Arc::new(Mutex::new(Vec::new()));
    let err = config
        .connect(RecordingTls {
            domains: Arc::clone(&domains),
        })
        .await
        .err()
        .expect("expected TLS hostname hook to stop connect");
    accept.abort();

    assert_eq!(
        err.source().map(ToString::to_string).as_deref(),
        Some("stop after TLS hostname check"),
        "unexpected connect error: {err:?}"
    );
    let seen = domains.lock().unwrap();
    assert!(!seen.is_empty());
    assert!(seen.iter().all(|domain| domain == NAME));
}

#[tokio::test]
async fn lifecycle_dsn_keeps_the_selected_database_and_hostname_after_recovery() {
    let mut config = serviceradar_integration_db::parse_pg_config(
        "postgres://fixture_role@db.example.test:5433/postgres?sslmode=verify-full",
        "synthetic admin DSN",
    )
    .unwrap();
    config.dbname("sr_core_test_dnsprobe");
    let mut calls = 0;
    resolve_with(&mut config, Duration::ZERO, async |host, port| {
        calls += 1;
        assert_eq!((host, port), (NAME, 5433));
        if calls == 1 {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "temporary lookup failure",
            ));
        }
        Ok(vec![IP])
    })
    .await
    .unwrap();

    assert_eq!(calls, 2);
    assert!(matches!(config.get_hosts(), [Host::Tcp(name)] if name == NAME));
    assert_eq!(config.get_hostaddrs(), &[IP]);
    assert_eq!(config.get_ports(), &[5433]);
    assert_eq!(config.get_dbname(), Some("sr_core_test_dnsprobe"));
    assert_eq!(config.get_user(), Some("fixture_role"));

    // An already resolved configuration must never consult DNS again.
    resolve_with(&mut config, Duration::ZERO, async |_, _| {
        panic!("redundant lookup")
    })
    .await
    .unwrap();
}

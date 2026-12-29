// Tests intentionally exercise classical `ring` peers against hybrid negotiation.
#![allow(deprecated)]

use crate::{Snapshot, Store, fingerprint, nats};
use async_nats::ConnectOptions;
use chrono::{Duration as ChronoDuration, Utc};
use rcgen::{BasicConstraints, CertificateParams, CertifiedIssuer, CertifiedKey, IsCa, KeyPair};
use rustls::NamedGroup;
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot};
use tokio_rustls::{TlsAcceptor, server::TlsStream};

async fn accept_nats_tls(
    listener: &TcpListener,
    acceptor: TlsAcceptor,
) -> std::io::Result<TlsStream<TcpStream>> {
    let (mut socket, _) = listener.accept().await?;
    socket
        .write_all(b"INFO {\"server_id\":\"SYNTHETIC_POLICY_SERVER\",\"version\":\"2.14.0\",\"proto\":1,\"max_payload\":1048576,\"tls_required\":true}\r\n")
        .await?;
    acceptor.accept(socket).await
}

async fn respond_to_nats_pings(tls: &mut TlsStream<TcpStream>) {
    let mut stream = BufReader::new(tls);
    let mut line = String::new();
    loop {
        line.clear();
        match stream.read_line(&mut line).await {
            Ok(0) | Err(_) => return,
            Ok(_) if line == "PING\r\n" => stream.get_mut().write_all(b"PONG\r\n").await.unwrap(),
            Ok(_) if line.starts_with("CONNECT ") => {}
            Ok(_) => panic!("unexpected NATS command: {line}"),
        }
    }
}

// The small protocol peer supplies actual TLS and the minimum NATS handshake.
// async-nats owns its real socket and reconnect task; no connection-close mock
// or callback invocation can make this test pass without EOF at the peer.
async fn nats_peer(
    cert: Vec<u8>,
    key: Vec<u8>,
    provider: CryptoProvider,
) -> (String, oneshot::Receiver<NamedGroup>, oneshot::Receiver<()>) {
    let tls = rustls::ServerConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(cert)],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key)),
        )
        .unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (group_tx, group_rx) = oneshot::channel();
    let (closed_tx, closed_rx) = oneshot::channel();
    tokio::spawn(async move {
        let mut tls = accept_nats_tls(&listener, TlsAcceptor::from(Arc::new(tls)))
            .await
            .unwrap();
        let group = tls.get_ref().1.negotiated_key_exchange_group().unwrap();
        let _ = group_tx.send(group.name());
        respond_to_nats_pings(&mut tls).await;
        let _ = closed_tx.send(());
    });
    (
        format!("nats://localhost:{}", address.port()),
        group_rx,
        closed_rx,
    )
}

/// A self-signed certificate authority with a key of its own.
pub(crate) fn authority(mut params: CertificateParams) -> CertifiedIssuer<'static, KeyPair> {
    params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    CertifiedIssuer::self_signed(params, KeyPair::generate().unwrap()).unwrap()
}

/// A certificate that `ca` signed, with a key of its own.
pub(crate) fn signed_by(
    ca: &CertifiedIssuer<'_, KeyPair>,
    params: &CertificateParams,
) -> CertifiedKey<KeyPair> {
    let signing_key = KeyPair::generate().unwrap();
    let cert = params.signed_by(&signing_key, ca).unwrap();
    CertifiedKey { cert, signing_key }
}

pub(crate) fn localhost() -> CertificateParams {
    CertificateParams::new(vec!["localhost".into()]).unwrap()
}

#[tokio::test]
async fn direct_nats_tls_prefers_hybrid_and_rereads_pem_on_reconnect() {
    use rustls::{RootCertStore, server::WebPkiClientVerifier};

    let named_authority = |name| {
        let mut params = CertificateParams::default();
        params
            .distinguished_name
            .push(rcgen::DnType::CommonName, name);
        authority(params)
    };
    let first_ca = named_authority("Synthetic NATS CA A");
    let second_ca = named_authority("Synthetic NATS CA B");
    let acceptor = |ca: &CertifiedIssuer<'_, KeyPair>, provider: CryptoProvider| {
        let server = signed_by(ca, &localhost());
        let mut roots = RootCertStore::empty();
        roots.add(ca.der().clone()).unwrap();
        let provider = Arc::new(provider);
        let verifier =
            WebPkiClientVerifier::builder_with_provider(Arc::new(roots), provider.clone())
                .build()
                .unwrap();
        let config = rustls::ServerConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .with_client_cert_verifier(verifier)
            .with_single_cert(
                vec![server.cert.der().clone()],
                PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(server.signing_key.serialize_der())),
            )
            .unwrap();
        TlsAcceptor::from(Arc::new(config))
    };
    let mut hybrid_and_classical = rustls::crypto::aws_lc_rs::default_provider();
    hybrid_and_classical.kx_groups = vec![
        rustls::crypto::aws_lc_rs::kx_group::X25519,
        rustls::crypto::aws_lc_rs::kx_group::X25519MLKEM768,
    ];
    let first_tls = acceptor(&first_ca, hybrid_and_classical);
    let mut classical = rustls::crypto::ring::default_provider();
    classical.kx_groups = vec![rustls::crypto::ring::kx_group::X25519];
    let second_tls = acceptor(&second_ca, classical);

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = format!("nats://{}", listener.local_addr().unwrap());
    let (observations, mut handshakes) = mpsc::channel(2);
    let (rotate, ready_to_rotate) = oneshot::channel();
    let broker = tokio::spawn(async move {
        let report = |stream: &TlsStream<TcpStream>| {
            let session = stream.get_ref().1;
            (
                session.negotiated_key_exchange_group().unwrap().name(),
                session.peer_certificates().unwrap()[0].to_vec(),
            )
        };
        for _ in 0..2 {
            assert!(accept_nats_tls(&listener, first_tls.clone()).await.is_err());
        }
        let mut stream = accept_nats_tls(&listener, first_tls).await.unwrap();
        observations.send(report(&stream)).await.unwrap();
        tokio::select! {
            _ = ready_to_rotate => {}
            _ = respond_to_nats_pings(&mut stream) => panic!("first connection closed before rotation"),
        }
        drop(stream);
        let mut stream = accept_nats_tls(&listener, second_tls).await.unwrap();
        observations.send(report(&stream)).await.unwrap();
        respond_to_nats_pings(&mut stream).await;
    });

    let files = tempfile::tempdir().unwrap();
    let ca_path = files.path().join("ca.pem");
    let cert_path = files.path().join("client.pem");
    let key_path = files.path().join("client-key.pem");
    let write_credentials = |ca: &CertifiedIssuer<'_, KeyPair>| {
        let client = signed_by(ca, &CertificateParams::default());
        std::fs::write(&ca_path, ca.pem()).unwrap();
        std::fs::write(&cert_path, client.cert.pem()).unwrap();
        std::fs::write(&key_path, client.signing_key.serialize_pem()).unwrap();
        client.cert.der().to_vec()
    };
    let first_cert = write_credentials(&first_ca);
    let options = |root: &std::path::Path| {
        nats::prefer_hybrid_key_exchange(
            ConnectOptions::new()
                .tls_server_name("localhost")
                .add_root_certificates(root.to_path_buf())
                .add_client_certificate(cert_path.clone(), key_path.clone()),
        )
    };
    fn tls_error(rejection: &async_nats::ConnectError) -> Option<&rustls::Error> {
        use std::error::Error as _;
        let mut current = rejection.source();
        while let Some(error) = current {
            if let Some(tls) = error
                .downcast_ref::<std::io::Error>()
                .and_then(std::io::Error::get_ref)
                .and_then(|inner| inner.downcast_ref::<rustls::Error>())
            {
                return Some(tls);
            }
            current = error.source();
        }
        None
    }
    let wrong_name = options(&ca_path)
        .tls_server_name("other-broker.example.test")
        .connect(&address)
        .await
        .unwrap_err();
    assert_eq!(wrong_name.kind(), async_nats::ConnectErrorKind::Tls);
    assert!(matches!(
        tls_error(&wrong_name),
        Some(rustls::Error::InvalidCertificate(
            rustls::CertificateError::NotValidForName
                | rustls::CertificateError::NotValidForNameContext { .. }
        ))
    ));
    let untrusted_ca = files.path().join("untrusted-ca.pem");
    std::fs::write(&untrusted_ca, second_ca.pem()).unwrap();
    let rejection = options(&untrusted_ca).connect(&address).await.unwrap_err();
    assert_eq!(
        tls_error(&rejection),
        Some(&rustls::Error::InvalidCertificate(
            rustls::CertificateError::UnknownIssuer
        )),
    );
    let client = options(&ca_path).connect(address).await.unwrap();
    assert_eq!(
        handshakes.recv().await.unwrap(),
        (NamedGroup::X25519MLKEM768, first_cert),
    );
    client.flush().await.unwrap();
    let second_cert = write_credentials(&second_ca);
    rotate.send(()).unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), handshakes.recv())
            .await
            .unwrap()
            .unwrap(),
        (NamedGroup::X25519, second_cert),
    );
    client.flush().await.unwrap();
    broker.abort();
}

fn apply(store: &Store, lifetime: ChronoDuration, allowed: &[String]) {
    let now = Utc::now();
    store
        .apply(Snapshot {
            version: 1,
            generated_at: now,
            valid_until: now + lifetime,
            allowed_fingerprints: allowed.to_vec(),
        })
        .unwrap();
}

#[tokio::test]
async fn policy_closes_actual_nats_socket_and_preserves_same_serial_control() {
    let ca = authority(CertificateParams::default());
    let certificate = || {
        let mut params = localhost();
        params.serial_number = Some(7_u64.into());
        signed_by(&ca, &params)
    };
    let a = certificate();
    let b = certificate();
    let a_der = a.cert.der().to_vec();
    let b_der = b.cert.der().to_vec();
    let fp_a = fingerprint(&CertificateDer::from(a_der.clone()));
    let fp_b = fingerprint(&CertificateDer::from(b_der.clone()));
    assert_ne!(fp_a, fp_b);
    let (address_a, group_a, closed_a) = nats_peer(
        a_der,
        a.signing_key.serialize_der(),
        rustls::crypto::aws_lc_rs::default_provider(),
    )
    .await;
    let (address_b, _, closed_b) = nats_peer(
        b_der,
        b.signing_key.serialize_der(),
        rustls::crypto::ring::default_provider(),
    )
    .await;
    let files = tempfile::tempdir().unwrap();
    let ca_path = files.path().join("ca.pem");
    let cert_path = files.path().join("client.pem");
    let key_path = files.path().join("client-key.pem");
    std::fs::write(&ca_path, ca.pem()).unwrap();
    std::fs::write(&cert_path, a.cert.pem()).unwrap();
    std::fs::write(&key_path, a.signing_key.serialize_pem()).unwrap();
    let store = Arc::new(Store::default());
    apply(
        &store,
        ChronoDuration::seconds(20),
        &[fp_a.clone(), fp_b.clone()],
    );
    let (client_a, guard_a) = nats::connect_with_store(
        ConnectOptions::new().max_reconnects(1),
        address_a,
        store.clone(),
        &ca_path,
        &cert_path,
        &key_path,
    )
    .await
    .unwrap();
    let (client_b, guard_b) = nats::connect_with_store(
        ConnectOptions::new().max_reconnects(1),
        address_b,
        store.clone(),
        &ca_path,
        &cert_path,
        &key_path,
    )
    .await
    .unwrap();
    let guard_a = guard_a.unwrap();
    let guard_b = guard_b.unwrap();
    assert_eq!(group_a.await.unwrap(), NamedGroup::X25519MLKEM768);
    client_a.flush().await.unwrap();
    client_b.flush().await.unwrap();
    apply(&store, ChronoDuration::seconds(1), &[fp_b]);
    assert!(guard_a.ensure_authorized().is_err());
    tokio::time::timeout(Duration::from_secs(3), closed_a)
        .await
        .unwrap()
        .unwrap();
    guard_b.ensure_authorized().unwrap();
    client_b.flush().await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), closed_b)
        .await
        .unwrap()
        .unwrap();
    assert!(guard_b.ensure_authorized().is_err());
}

#[test]
fn policy_retains_webpki_and_hostname_checks_and_rejects_stale_refresh() {
    use rustls::client::WebPkiServerVerifier;
    use rustls::client::danger::ServerCertVerifier;
    use rustls::pki_types::{ServerName, UnixTime};
    let ca = authority(CertificateParams::default());
    let cert = signed_by(&ca, &localhost()).cert.der().clone();
    let fp = fingerprint(&cert);
    let store = Arc::new(Store::default());
    assert!(store.authorize(&fp).is_err());
    let snapshot = Snapshot {
        version: 1,
        generated_at: Utc::now(),
        valid_until: Utc::now() + ChronoDuration::seconds(20),
        allowed_fingerprints: vec![fp.clone()],
    };
    // Fresh replicas consume the authority's wire representation, not local state.
    let bytes = serde_json::to_vec(&snapshot).unwrap();
    store
        .apply(serde_json::from_slice(&bytes).unwrap())
        .unwrap();
    let replica = Store::default();
    replica
        .apply(serde_json::from_slice(&bytes).unwrap())
        .unwrap();
    replica.authorize(&fp).unwrap();
    for invalid in [
        Snapshot {
            version: 2,
            ..snapshot.clone()
        },
        Snapshot {
            valid_until: snapshot.generated_at + ChronoDuration::seconds(31),
            ..snapshot.clone()
        },
        Snapshot {
            generated_at: snapshot.generated_at - ChronoDuration::seconds(1),
            ..snapshot.clone()
        },
        Snapshot {
            allowed_fingerprints: vec![],
            ..snapshot.clone()
        },
    ] {
        assert!(store.apply(invalid).is_err());
        store.authorize(&fp).unwrap();
    }
    let mut roots = rustls::RootCertStore::empty();
    roots.add(ca.der().clone()).unwrap();
    let base = WebPkiServerVerifier::builder_with_provider(
        Arc::new(roots),
        Arc::new(rustls::crypto::ring::default_provider()),
    )
    .build()
    .unwrap();
    let verifier = crate::PolicyVerifier::new(base, store);
    assert!(
        verifier
            .verify_server_cert(
                &cert,
                &[],
                &ServerName::try_from("localhost").unwrap(),
                &[],
                UnixTime::now()
            )
            .is_ok()
    );
    assert!(
        verifier
            .verify_server_cert(
                &cert,
                &[],
                &ServerName::try_from("wrong.example.test").unwrap(),
                &[],
                UnixTime::now()
            )
            .is_err()
    );
    // Removing trust anchors must fail even though the exact leaf is allowlisted.
    let unrelated_key = KeyPair::generate().unwrap();
    let unrelated = CertificateParams::default()
        .self_signed(&unrelated_key)
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(unrelated.der().clone()).unwrap();
    let base = WebPkiServerVerifier::builder_with_provider(
        Arc::new(roots),
        Arc::new(rustls::crypto::ring::default_provider()),
    )
    .build()
    .unwrap();
    let verifier = crate::PolicyVerifier::new(base, Arc::new(replica));
    assert!(
        verifier
            .verify_server_cert(
                &cert,
                &[],
                &ServerName::try_from("localhost").unwrap(),
                &[],
                UnixTime::now()
            )
            .is_err()
    );
}

#[test]
fn fresh_admission_restores_publishing_after_unconfirmed_only_while_transport_is_up() {
    use crate::Admission;
    use nats::EnforcementStatus;

    // Oracle: async-nats `connection_state` is the transport fact. A valid
    // snapshot must not report Connected after the socket has dropped, and an
    // Unconfirmed client whose socket never left must publish again.
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::Unconfirmed, Admission::Fresh, true),
        Some(EnforcementStatus::Connected)
    );
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::Disconnecting, Admission::Fresh, true),
        Some(EnforcementStatus::Connected)
    );
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::Disconnected, Admission::Fresh, true),
        Some(EnforcementStatus::Connected)
    );
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::Unconfirmed, Admission::Fresh, false),
        None
    );
    assert_eq!(
        super::restored_enforcement(
            EnforcementStatus::Disconnected,
            Admission::StaleLocal,
            false
        ),
        None
    );
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::Connected, Admission::StaleLocal, true),
        Some(EnforcementStatus::StaleLocal)
    );
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::StaleLocal, Admission::StaleLocal, true),
        None
    );
    assert_eq!(
        super::restored_enforcement(EnforcementStatus::StaleLocal, Admission::Fresh, true),
        Some(EnforcementStatus::Connected)
    );
}

#[tokio::test]
async fn enrolled_local_leaf_survives_stale_policy_but_closes_on_revocation_and_certificate_expiry()
{
    use chrono::{Datelike, Timelike};
    let ca = authority(CertificateParams::default());
    let dns_name = "leaf-synthetic-server.default.serviceradar";
    let certificate = |short_lived: bool| {
        let mut params = localhost();
        params
            .subject_alt_names
            .push(rcgen::SanType::DnsName(dns_name.try_into().unwrap()));
        if short_lived {
            let now = Utc::now();
            params.not_after = rcgen::date_time_ymd(now.year(), now.month() as u8, now.day() as u8)
                + Duration::from_secs(u64::from(now.num_seconds_from_midnight()) + 4);
        }
        signed_by(&ca, &params)
    };
    let a = certificate(false);
    let b = certificate(true);
    let a_der = a.cert.der().to_vec();
    let b_der = b.cert.der().to_vec();
    let fp_a = fingerprint(&CertificateDer::from(a_der.clone()));
    let fp_b = fingerprint(&CertificateDer::from(b_der.clone()));
    let (address_a, _, closed_a) = nats_peer(
        a_der,
        a.signing_key.serialize_der(),
        rustls::crypto::ring::default_provider(),
    )
    .await;
    let (address_b, _, closed_b) = nats_peer(
        b_der,
        b.signing_key.serialize_der(),
        rustls::crypto::ring::default_provider(),
    )
    .await;
    let files = tempfile::tempdir().unwrap();
    let ca_path = files.path().join("ca.pem");
    let cert_path = files.path().join("client.pem");
    let key_path = files.path().join("key.pem");
    std::fs::write(&ca_path, ca.pem()).unwrap();
    std::fs::write(&cert_path, a.cert.pem()).unwrap();
    std::fs::write(&key_path, a.signing_key.serialize_pem()).unwrap();
    let store = Arc::new(Store::default());
    let now = Utc::now();
    // A process restarted during the outage consumes only the already verified
    // root-owned snapshot. Strict callers still reject its expired lease.
    store
        .restore_local(Snapshot {
            version: 1,
            generated_at: now - ChronoDuration::seconds(20),
            valid_until: now - ChronoDuration::seconds(1),
            allowed_fingerprints: vec![fp_a.clone(), fp_b.clone()],
        })
        .unwrap();
    assert!(store.authorize(&fp_a).is_err());
    let managed = |address: &str| super::ManagedPolicy {
        store: store.clone(),
        file: None,
        local_leaf: Some(super::LocalLeafBinding {
            version: 1,
            endpoint: address.replace("nats://", "tls://"),
            server_dns_name: dns_name.into(),
        }),
    };
    let (client_a, guard_a) = super::connect_managed(
        ConnectOptions::new().max_reconnects(1),
        &address_a,
        managed(&address_a),
        &ca_path,
        &cert_path,
        &key_path,
    )
    .await
    .unwrap();
    let (client_b, guard_b) = super::connect_managed(
        ConnectOptions::new().max_reconnects(1),
        &address_b,
        managed(&address_b),
        &ca_path,
        &cert_path,
        &key_path,
    )
    .await
    .unwrap();
    let guard_a = guard_a.unwrap();
    let guard_b = guard_b.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while guard_a.status() != nats::EnforcementStatus::StaleLocal {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    guard_a.ensure_authorized().unwrap();
    client_a.flush().await.unwrap();
    client_b.flush().await.unwrap();
    apply(&store, ChronoDuration::milliseconds(250), &[fp_b]);
    assert!(guard_a.ensure_authorized().is_err());
    tokio::time::timeout(Duration::from_secs(2), closed_a)
        .await
        .unwrap()
        .unwrap();
    guard_b.ensure_authorized().unwrap();
    client_b.flush().await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), closed_b)
        .await
        .unwrap()
        .unwrap();
    assert!(guard_b.ensure_authorized().is_err());
}

#[tokio::test]
async fn local_leaf_binding_rejects_another_endpoint_and_another_dns_name() {
    use rustls::client::WebPkiServerVerifier;
    use rustls::client::danger::ServerCertVerifier;
    use rustls::pki_types::{ServerName, UnixTime};
    let ca = authority(CertificateParams::default());
    let mut params = localhost();
    params.subject_alt_names.push(rcgen::SanType::DnsName(
        "other-server.default.serviceradar".try_into().unwrap(),
    ));
    let der = signed_by(&ca, &params).cert.der().clone();
    let store = Arc::new(Store::default());
    apply(&store, ChronoDuration::seconds(20), &[fingerprint(&der)]);
    let mut roots = rustls::RootCertStore::empty();
    roots.add(ca.der().clone()).unwrap();
    let base = WebPkiServerVerifier::builder_with_provider(
        Arc::new(roots),
        Arc::new(rustls::crypto::ring::default_provider()),
    )
    .build()
    .unwrap();
    let verifier = crate::PolicyVerifier::new(base, store.clone())
        .for_local_leaf("enrolled-server.default.serviceradar".into());
    assert!(
        verifier
            .verify_server_cert(
                &der,
                &[],
                &ServerName::try_from("localhost").unwrap(),
                &[],
                UnixTime::now()
            )
            .is_err()
    );
    let policy = super::ManagedPolicy {
        store,
        file: None,
        local_leaf: Some(super::LocalLeafBinding {
            version: 1,
            endpoint: "tls://localhost:4222".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        }),
    };
    let missing = std::path::Path::new("synthetic-unused.pem");
    let error = super::connect_managed(
        ConnectOptions::new(),
        "tls://localhost:4223",
        policy,
        missing,
        missing,
        missing,
    )
    .await
    .err()
    .unwrap();
    assert!(
        matches!(error.downcast_ref(), Some(crate::Error::InvalidConfig(_))),
        "{error:?}"
    );
    assert_eq!(
        error.to_string(),
        "NATS endpoint differs from enrolled local leaf binding"
    );

    for bad_binding in [
        super::LocalLeafBinding {
            version: 2,
            endpoint: "tls://localhost:4222".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        },
        super::LocalLeafBinding {
            version: 1,
            endpoint: "tls://localhost:0".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        },
        super::LocalLeafBinding {
            version: 1,
            endpoint: "not a url".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        },
    ] {
        let error = super::connect_managed(
            ConnectOptions::new(),
            "tls://localhost:4222",
            super::ManagedPolicy {
                store: Arc::new(Store::default()),
                file: None,
                local_leaf: Some(bad_binding),
            },
            missing,
            missing,
            missing,
        )
        .await
        .err()
        .unwrap();
        assert!(
            matches!(error.downcast_ref(), Some(crate::Error::InvalidConfig(_))),
            "{error:?}"
        );
        assert_eq!(error.to_string(), "invalid enrolled local leaf binding");
    }
}

#[tokio::test]
async fn peer_tls_authorizes_publishing_peer_independently_of_control_peer() {
    use rustls::pki_types::ServerName;
    use tokio::net::TcpStream;
    use tokio_rustls::TlsConnector;

    let ca = authority(CertificateParams::default());
    let server_a = signed_by(&ca, &localhost());
    let server_b = signed_by(&ca, &localhost());
    let client_cert = signed_by(&ca, &CertificateParams::new(vec!["client".into()]).unwrap());
    let fp_a = fingerprint(server_a.cert.der());
    let fp_b = fingerprint(server_b.cert.der());

    let dir = tempfile::tempdir().unwrap();
    let ca_file = dir.path().join("ca.pem");
    let cert_file = dir.path().join("client.pem");
    let key_file = dir.path().join("client-key.pem");
    std::fs::write(&ca_file, ca.pem()).unwrap();
    std::fs::write(&cert_file, client_cert.cert.pem()).unwrap();
    std::fs::write(&key_file, client_cert.signing_key.serialize_pem()).unwrap();

    let (address_a, _, _closed_a) = nats_peer(
        server_a.cert.der().to_vec(),
        server_a.signing_key.serialize_der(),
        rustls::crypto::ring::default_provider(),
    )
    .await;

    let srv_b_tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_no_client_auth()
    .with_single_cert(
        vec![CertificateDer::from(server_b.cert.der().to_vec())],
        PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(
            server_b.signing_key.serialize_der(),
        )),
    )
    .unwrap();
    let listener_b = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr_b = listener_b.local_addr().unwrap();
    let address_b = format!("nats://localhost:{}", addr_b.port());
    let acceptor_b = TlsAcceptor::from(Arc::new(srv_b_tls));
    let peer_b_task = tokio::spawn(async move {
        loop {
            let Ok((mut tcp, _)) = listener_b.accept().await else {
                break;
            };
            let acceptor = acceptor_b.clone();
            tokio::spawn(async move {
                let _ = tokio::io::AsyncWriteExt::write_all(
                    &mut tcp,
                    b"INFO {\"tls_required\":true,\"headers\":true,\"max_payload\":1048576}\r\n",
                )
                .await;
                if let Ok(mut tls) = acceptor.accept(tcp).await {
                    respond_to_nats_pings(&mut tls).await;
                }
            });
        }
    });
    let tcp_addr_b = format!("127.0.0.1:{}", addr_b.port());

    let store = Arc::new(Store::default());
    apply(&store, ChronoDuration::seconds(20), std::slice::from_ref(&fp_a));

    // Control connection connects to peer A (allowed).
    let (_control_client, guard) = super::connect_with_store(
        ConnectOptions::new(),
        &address_a,
        store.clone(),
        &ca_file,
        &cert_file,
        &key_file,
    )
    .await
    .unwrap();
    let guard = guard.expect("control guard");
    guard.ensure_authorized().unwrap();

    // Independent publishing TLS config rejects peer B while only peer A is allowed.
    let (pub_tls, peer_guard) = guard
        .peer_tls(&address_b, &ca_file, &cert_file, &key_file)
        .unwrap();
    assert!(peer_guard.ensure_authorized().is_err());

    let connector = TlsConnector::from(pub_tls.clone());
    let tcp_b = TcpStream::connect(&tcp_addr_b).await.unwrap();
    // Skip INFO line from nats_peer before STARTTLS.
    let mut reader = tokio::io::BufReader::new(tcp_b);
    let mut info_line = String::new();
    tokio::io::AsyncBufReadExt::read_line(&mut reader, &mut info_line)
        .await
        .unwrap();
    assert!(
        connector
            .connect(
                ServerName::try_from("localhost").unwrap(),
                reader.into_inner()
            )
            .await
            .is_err(),
        "publishing TLS handshake must reject peer B while only peer A is allowed"
    );

    // Allow both A and B; publishing socket handshake with peer B now succeeds.
    apply(&store, ChronoDuration::seconds(20), &[fp_a.clone(), fp_b]);
    let tcp_b = TcpStream::connect(&tcp_addr_b).await.unwrap();
    let mut reader = tokio::io::BufReader::new(tcp_b);
    info_line.clear();
    tokio::io::AsyncBufReadExt::read_line(&mut reader, &mut info_line)
        .await
        .unwrap();
    let _tls_b = connector
        .connect(
            ServerName::try_from("localhost").unwrap(),
            reader.into_inner(),
        )
        .await
        .expect("peer B authorized");
    peer_guard.ensure_authorized().unwrap();

    // Revoke peer B while keeping peer A authorized: control stays allowed, publishing is denied.
    apply(&store, ChronoDuration::seconds(20), &[fp_a]);
    guard.ensure_authorized().unwrap();
    assert!(
        peer_guard.ensure_authorized().is_err(),
        "revoking publishing peer B must deny peer_guard even while control peer A stays authorized"
    );

    // Clearing the peer requires a fresh handshake before authorization can pass again.
    peer_guard.clear_peer();
    assert!(peer_guard.ensure_authorized().is_err());
    peer_b_task.abort();
}

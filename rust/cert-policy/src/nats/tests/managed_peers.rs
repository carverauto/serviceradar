use super::*;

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
    let managed = |address: &str| nats::ManagedPolicy {
        store: store.clone(),
        file: None,
        local_leaf: Some(nats::LocalLeafBinding {
            version: 1,
            endpoint: address.replace("nats://", "tls://"),
            server_dns_name: dns_name.into(),
        }),
    };
    let (client_a, guard_a) = nats::connect_managed(
        ConnectOptions::new().max_reconnects(1),
        &address_a,
        managed(&address_a),
        &ca_path,
        &cert_path,
        &key_path,
    )
    .await
    .unwrap();
    let (client_b, guard_b) = nats::connect_managed(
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
    let policy = nats::ManagedPolicy {
        store,
        file: None,
        local_leaf: Some(nats::LocalLeafBinding {
            version: 1,
            endpoint: "tls://localhost:4222".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        }),
    };
    let missing = std::path::Path::new("synthetic-unused.pem");
    let error = nats::connect_managed(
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
        nats::LocalLeafBinding {
            version: 2,
            endpoint: "tls://localhost:4222".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        },
        nats::LocalLeafBinding {
            version: 1,
            endpoint: "tls://localhost:0".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        },
        nats::LocalLeafBinding {
            version: 1,
            endpoint: "not a url".into(),
            server_dns_name: "enrolled-server.default.serviceradar".into(),
        },
    ] {
        let error = nats::connect_managed(
            ConnectOptions::new(),
            "tls://localhost:4222",
            nats::ManagedPolicy {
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
    apply(
        &store,
        ChronoDuration::seconds(20),
        std::slice::from_ref(&fp_a),
    );

    // Control connection connects to peer A (allowed).
    let (_control_client, guard) = nats::connect_with_store(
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

#[cfg(unix)]
#[test]
fn managed_policy_rejects_untrusted_paths_without_retrying() {
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixListener;
    use std::path::Path;
    use std::process::Command;

    let parent = tempfile::tempdir().unwrap();
    std::fs::set_permissions(parent.path(), std::fs::Permissions::from_mode(0o770)).unwrap();
    let binding = parent.path().join("binding.json");
    std::fs::write(&binding, b"{}").unwrap();
    let error = nats::read_local_leaf_binding(&binding).unwrap_err();
    assert!(
        matches!(error.downcast_ref(), Some(crate::Error::InvalidConfig(_))),
        "{error}"
    );
    assert!(error.to_string().contains("root-owned"), "{error}");

    let directory = crate::read_privileged_json::<serde_json::Value>(Path::new("/")).unwrap_err();
    assert!(
        matches!(
            directory.downcast_ref(),
            Some(crate::Error::InvalidConfig(_))
        ),
        "{directory}"
    );
    assert!(
        directory.to_string().contains("regular file"),
        "{directory}"
    );

    let not_a_directory = nats::read_local_leaf_binding(&binding.join("child.json")).unwrap_err();
    assert!(
        matches!(
            not_a_directory.downcast_ref(),
            Some(crate::Error::InvalidConfig(_))
        ),
        "{not_a_directory}"
    );
    assert!(
        not_a_directory.to_string().contains("regular file"),
        "{not_a_directory}"
    );

    let socket_path = parent.path().join("policy.sock");
    let _socket = UnixListener::bind(&socket_path).unwrap();
    std::fs::set_permissions(&socket_path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let socket = crate::read_privileged_json::<serde_json::Value>(&socket_path).unwrap_err();
    assert!(
        matches!(socket.downcast_ref(), Some(crate::Error::InvalidConfig(_))),
        "{socket}"
    );
    assert!(socket.to_string().contains("regular file"), "{socket}");

    let fifo_path = parent.path().join("policy.fifo");
    let status = Command::new("mkfifo").arg(&fifo_path).status().unwrap();
    assert!(status.success(), "mkfifo failed");
    std::fs::set_permissions(&fifo_path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let fifo = crate::read_privileged_json::<serde_json::Value>(&fifo_path).unwrap_err();
    assert!(
        matches!(fifo.downcast_ref(), Some(crate::Error::InvalidConfig(_))),
        "{fifo}"
    );
    assert!(fifo.to_string().contains("regular file"), "{fifo}");

    let missing = nats::read_local_leaf_binding(&parent.path().join("missing.json")).unwrap_err();
    assert_eq!(
        missing.downcast_ref::<std::io::Error>().unwrap().kind(),
        std::io::ErrorKind::NotFound
    );
}

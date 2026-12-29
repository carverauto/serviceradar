use super::*;
/// A directory the managed policy loader accepts: it and every parent owned by
/// root and writable by nobody else. Only root can create one.
#[cfg(unix)]
fn privileged_directory() -> Option<tempfile::TempDir> {
    use std::os::unix::fs::MetadataExt;
    let directory = tempfile::tempdir_in("/").ok()?;
    (std::fs::metadata(directory.path()).ok()?.uid() == 0).then_some(directory)
}

#[cfg(unix)]
fn write_policy(path: &std::path::Path, allowed_fingerprint: String) {
    let now = chrono::Utc::now();
    let snapshot = serviceradar_cert_policy::Snapshot {
        version: 1,
        generated_at: now,
        valid_until: now + chrono::Duration::seconds(30),
        allowed_fingerprints: vec![allowed_fingerprint],
    };
    // Rename into place so the publisher never reads a partial policy.
    let staged = path.with_extension("staged");
    std::fs::write(&staged, serde_json::to_vec(&snapshot).unwrap()).unwrap();
    std::fs::rename(staged, path).unwrap();
}

#[cfg(unix)]
#[test]
fn revoked_broker_certificate_fails_the_publisher_with_acknowledgments_pending() {
    use rcgen::{BasicConstraints, CertificateParams, CertifiedIssuer, IsCa, KeyPair, SanType};
    use rustls::pki_types::{CertificateDer, pem::PemObject};

    let Some(privileged) = privileged_directory() else {
        // //rust/flowgger:flowgger_managed_policy_test runs this as root and sets
        // the variable, so the case cannot be skipped everywhere.
        assert!(
            std::env::var_os("FLOWGGER_REQUIRE_MANAGED_POLICY_TEST").is_none(),
            "the managed policy test must run as root"
        );
        eprintln!("skipped: a managed certificate policy file must be root-owned");
        return;
    };

    // The log collector binary selects this provider at startup.
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();

    let mut authority = CertificateParams::default();
    authority.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    let authority = CertifiedIssuer::self_signed(authority, KeyPair::generate().unwrap()).unwrap();
    let leaf = || {
        let mut params = CertificateParams::default();
        params.subject_alt_names = vec![
            SanType::IpAddress("127.0.0.1".parse().unwrap()),
            SanType::DnsName("leaf.example.com".try_into().unwrap()),
        ];
        let key = KeyPair::generate().unwrap();
        let certificate = params.signed_by(&key, &authority).unwrap();
        (certificate.pem(), key.serialize_pem())
    };
    let ((broker_pem, broker_key), (client_pem, client_key)) = (leaf(), leaf());
    let fingerprint = |pem: &str| {
        serviceradar_cert_policy::fingerprint(
            &CertificateDer::from_pem_slice(pem.as_bytes()).unwrap(),
        )
    };
    let (broker_fingerprint, client_fingerprint) =
        (fingerprint(&broker_pem), fingerprint(&client_pem));

    let files = tempfile::tempdir().unwrap();
    let file = |name: &str, contents: String| {
        let path = files.path().join(name);
        std::fs::write(&path, contents).unwrap();
        path
    };
    let authority_file = file("ca.pem", authority.pem());
    let broker_certificate = file("broker.pem", broker_pem);
    let broker_key = file("broker-key.pem", broker_key);
    let client_certificate = file("client.pem", client_pem);
    let client_key = file("client-key.pem", client_key);
    let policy = privileged.path().join("nats-policy.json");
    write_policy(&policy, broker_fingerprint);

    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let mut broker = Broker::start_with(&[
            "--tls".as_ref(),
            "--tlscert".as_ref(),
            broker_certificate.as_os_str(),
            "--tlskey".as_ref(),
            broker_key.as_os_str(),
        ]);
        broker.url = broker.url.replace("nats://", "tls://");
        let js = broker
            .connect_with(|| {
                ConnectOptions::new()
                    .add_root_certificates(authority_file.clone())
                    .require_tls(true)
            })
            .await;
        let binding = privileged.path().join("binding.json");
        let bind = |endpoint: &str| {
            std::fs::write(
                &binding,
                format!(
                    r#"{{"version":1,"endpoint":"{endpoint}","server_dns_name":"leaf.example.com"}}"#
                ),
            )
            .unwrap();
        };
        let (worker, tx) = worker_with(
            &broker.url,
            2,
            1024,
            500,
            &format!(
                r#"nats_tls_ca_file = {authority_file:?}
nats_tls_cert = {client_certificate:?}
nats_tls_key = {client_key:?}
nats_cert_policy_file = {policy:?}
nats_cert_policy_local_leaf_file = {binding:?}"#
            ),
        );
        let mut unlimited_cfg = worker.cfg.clone();
        unlimited_cfg.connect_attempts = 0;
        unlimited_cfg.connect_initial_backoff = Duration::from_millis(250);
        unlimited_cfg.connect_max_backoff = Duration::from_millis(250);
        let unlimited = NATSPublisher { cfg: unlimited_cfg };

        bind("tls://127.0.0.1:1");
        let err = timeout(Duration::from_secs(3), unlimited.connect_with_retry())
            .await
            .expect("mismatched local-leaf binding entered unlimited retry loop")
            .err()
            .expect("mismatched local-leaf binding must fail startup");
        assert!(err.to_string().contains("endpoint differs"), "{err}");

        std::fs::write(&binding, r#"{"version":2,"endpoint":"tls://127.0.0.1:1"}"#).unwrap();
        let err = timeout(Duration::from_secs(3), unlimited.connect_with_retry())
            .await
            .expect("invalid local-leaf binding entered unlimited retry loop")
            .err()
            .expect("invalid local-leaf binding must fail startup");
        assert!(
            err.to_string().contains("invalid enrolled local leaf binding"),
            "{err}"
        );

        let socket_path = privileged.path().join("policy.sock");
        let _socket = std::os::unix::net::UnixListener::bind(&socket_path).unwrap();
        let fifo_path = privileged.path().join("policy.fifo");
        let fifo_status = Command::new("mkfifo").arg(&fifo_path).status().unwrap();
        assert!(fifo_status.success(), "mkfifo failed");
        for path in [&socket_path, &fifo_path] {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
            let mut bad_cfg = unlimited.cfg.clone();
            bad_cfg.cert_policy_file = Some(path.clone());
            bad_cfg.cert_policy_local_leaf_file = None;
            let err = timeout(
                Duration::from_secs(3),
                NATSPublisher { cfg: bad_cfg }.connect_with_retry(),
            )
            .await
            .expect("non-regular policy path entered unlimited retry loop")
            .err()
            .expect("non-regular policy path must fail startup");
            assert!(err.to_string().contains("regular file"), "{err}");
        }

        let mut not_dir_cfg = unlimited.cfg.clone();
        not_dir_cfg.cert_policy_local_leaf_file = Some(policy.join("binding.json"));
        let err = timeout(
            Duration::from_secs(3),
            NATSPublisher { cfg: not_dir_cfg }.connect_with_retry(),
        )
        .await
        .expect("non-directory binding path entered unlimited retry loop")
        .err()
        .expect("non-directory binding path must fail startup");
        assert!(err.to_string().contains("regular file"), "{err}");

        assert!(
            js.get_stream("SYNTHETIC_LOGS").await.is_err(),
            "static managed-policy error must not touch streams"
        );

        // Records are stored but never acknowledged, so both stay pending.
        let mut stream = js
            .create_stream(jetstream::stream::Config {
                name: "SYNTHETIC_LOGS".into(),
                subjects: vec!["logs.normalized.syslog".into()],
                no_ack: true,
                duplicate_window: Duration::from_secs(120),
                ..Default::default()
            })
            .await
            .unwrap();
        bind(&broker.url);
        tx.send(sized_record(b'a', 64)).unwrap();
        tx.send(sized_record(b'b', 64)).unwrap();
        drop(tx);
        let publishing = tokio::spawn(worker.run());
        timeout(Duration::from_secs(10), async {
            while stream.info().await.unwrap().state.messages < 2 {
                assert!(
                    !publishing.is_finished(),
                    "publisher exited while its broker certificate was authorized"
                );
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("publisher did not send its records over the managed connection");

        // The policy stays fresh and valid; it no longer lists the broker.
        write_policy(&policy, client_fingerprint);
        let error = timeout(Duration::from_secs(20), publishing)
            .await
            .expect("publisher kept running after its broker certificate was revoked")
            .unwrap()
            .unwrap_err();
        assert!(
            error.contains("NATS reconnect failed while retaining pending records"),
            "{error}"
        );
        assert_eq!(stream.info().await.unwrap().state.messages, 2);
    });
}

#[cfg(unix)]
fn signal_broker(broker: &Broker, signal: &str) {
    let status = Command::new("kill")
        .args([signal, &broker.process.id().to_string()])
        .status()
        .unwrap();
    assert!(status.success(), "kill {signal} failed");
}

#[cfg(unix)]
#[test]
fn fatal_error_waits_one_publish_timeout_for_admitted_records() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        for broker_resumes in [true, false] {
            let mut broker = Broker::start();
            let js = broker.connect().await;
            let mut stream = js
                .create_stream(jetstream::stream::Config {
                    name: "SYNTHETIC_LOGS".into(),
                    subjects: vec!["logs.normalized.syslog".into()],
                    ..Default::default()
                })
                .await
                .unwrap();
            let (worker, tx) = worker_with(&broker.url, 4, 256, 2_000, "");
            let publishing = tokio::spawn(worker.run());
            tx.send(sized_record(b'a', 64)).unwrap();
            timeout(Duration::from_secs(5), async {
                while stream.info().await.unwrap().state.messages < 1 {
                    sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .expect("publisher did not connect and publish");

            // A stopped broker acknowledges nothing, so the next two records
            // stay pending when the record over the byte budget arrives.
            signal_broker(&broker, "-STOP");
            tx.send(sized_record(b'b', 64)).unwrap();
            tx.send(sized_record(b'c', 64)).unwrap();
            tx.send(sized_record(b'x', 257)).unwrap();
            let failed = Instant::now();
            sleep(Duration::from_millis(300)).await;
            assert!(
                !publishing.is_finished(),
                "publisher abandoned its admitted records at once"
            );

            if broker_resumes {
                signal_broker(&broker, "-CONT");
                let error = timeout(Duration::from_millis(1_500), publishing)
                    .await
                    .expect("publisher kept waiting after its records were acknowledged")
                    .unwrap()
                    .unwrap_err();
                assert!(
                    error.contains("exceeding output.nats_max_inflight_bytes=256")
                        && !error.contains("abandoned"),
                    "{error}"
                );
                assert_eq!(stream.info().await.unwrap().state.messages, 3);
            } else {
                let error = timeout(Duration::from_secs(10), publishing)
                    .await
                    .expect("publisher never gave up on a broker that stopped answering")
                    .unwrap()
                    .unwrap_err();
                assert!(
                    error.contains("exceeding output.nats_max_inflight_bytes=256")
                        && error.contains("abandoned 2 pending and 0 staged"),
                    "{error}"
                );
                assert!(
                    failed.elapsed() >= Duration::from_millis(1_900),
                    "publisher gave up after {:?}, before one publish timeout",
                    failed.elapsed()
                );
            }
            drop(tx);
        }
    });
}

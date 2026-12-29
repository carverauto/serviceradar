// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[tokio::test]
async fn unary_capabilities_probe_and_nats_responder_emits_ocsf_6007() -> Result<()> {
    install_aws_lc();
    tokio::task::LocalSet::new()
        .run_until(timeout(Duration::from_secs(20), async {
            let broker = Broker::start().await?;
            let mut events_stream = broker
                .js
                .create_stream(stream::Config {
                    name: "events".into(),
                    subjects: vec!["events.ocsf.>".into()],
                    ..Default::default()
                })
                .await?;

            let good = peer::start_scenario(peer::Scenario::AiFabricFull).await?;
            let bad = peer::start_scenario(peer::Scenario::Incompatible {
                proto: false,
                openconfig_interfaces: true,
            })
            .await?;

            let mut good_roots = rustls::RootCertStore::empty();
            good_roots.add(good.ca.clone().into())?;
            let report = probe_capabilities(
                good.addr,
                "localhost",
                good_roots,
                None,
                None,
                Duration::from_secs(5),
            )
            .await?;
            assert!(report.supported);
            assert!(report.has_proto);
            assert!(report.openconfig_interfaces_supported);
            assert!(report.openconfig_qos);
            assert!(report.openconfig_platform_transceiver);
            assert!(report.wjh_supported);

            let mut bad_roots = rustls::RootCertStore::empty();
            bad_roots.add(bad.ca.clone().into())?;
            let bad_report = probe_capabilities(
                bad.addr,
                "localhost",
                bad_roots,
                None,
                None,
                Duration::from_secs(5),
            )
            .await?;
            assert!(!bad_report.supported);
            assert!(!bad_report.has_proto);
            assert_eq!(
                bad_report.error_code.as_deref(),
                Some("incompatible_capabilities")
            );

            // Two queue-subscribed replicas on serviceradar.control.gnmi.probe.<pool_id>
            // ensure each request runs once and emits exactly one OCSF 6007 event.
            let cfg1 = DaemonConfig {
                pool_id: "pool-p".into(),
                nats_url: format!("nats://{}", broker.addr),
                replica_id: "probe-rep-1".into(),
                ..DaemonConfig::default()
            };
            let cfg2 = DaemonConfig {
                pool_id: "pool-p".into(),
                nats_url: format!("nats://{}", broker.addr),
                replica_id: "probe-rep-2".into(),
                ..DaemonConfig::default()
            };
            let qgroup = probe_queue_group("pool-p");
            let sub1 = broker
                .client
                .queue_subscribe(probe_subject("pool-p"), qgroup.clone())
                .await?;
            let sub2 = broker
                .client
                .queue_subscribe(probe_subject("pool-p"), qgroup)
                .await?;
            broker.client.flush().await?;
            let srv_client1 = broker.client.clone();
            let srv_client2 = broker.client.clone();
            let (stop, mut stop1) = watch::channel(false);
            let mut stop2 = stop1.clone();
            let srv1 = tokio::task::spawn_local(async move {
                serve_probe_requests(&cfg1, &srv_client1, sub1, &mut stop1).await
            });
            let srv2 = tokio::task::spawn_local(async move {
                serve_probe_requests(&cfg2, &srv_client2, sub2, &mut stop2).await
            });

            let req = ProbeRequest {
                schema: Some(PROBE_REQUEST_SCHEMA_V1.into()),
                pool_id: Some("pool-p".into()),
                endpoint: good.addr.to_string(),
                device_uid: Some("switch/probe-1".into()),
                tls_mode: Some("verified_tls".into()),
                server_name: Some("localhost".into()),
                credential_grant_id: None,
                ca_pem: Some(good.ca_pem.clone()),
                timeout_ms: Some(5000),
            };
            let reply = broker
                .client
                .request(probe_subject("pool-p"), serde_json::to_vec(&req)?.into())
                .await?;
            let decoded: CapabilitiesReport = serde_json::from_slice(&reply.payload)?;
            assert!(decoded.supported);
            assert!(decoded.wjh_supported);
            wait_for_scans(&mut events_stream, 1).await?;

            let bad_req = ProbeRequest {
                schema: Some(PROBE_REQUEST_SCHEMA_V1.into()),
                pool_id: Some("pool-p".into()),
                endpoint: bad.addr.to_string(),
                device_uid: Some("switch/probe-bad".into()),
                tls_mode: Some("verified_tls".into()),
                server_name: Some("localhost".into()),
                credential_grant_id: None,
                ca_pem: Some(bad.ca_pem.clone()),
                timeout_ms: Some(5000),
            };
            let bad_reply = broker
                .client
                .request(
                    probe_subject("pool-p"),
                    serde_json::to_vec(&bad_req)?.into(),
                )
                .await?;
            let bad_decoded: CapabilitiesReport = serde_json::from_slice(&bad_reply.payload)?;
            assert!(!bad_decoded.supported);
            wait_for_scans(&mut events_stream, 2).await?;
            stop.send(true)?;
            srv1.await??;
            srv2.await??;
            assert_eq!(events_stream.info().await?.state.messages, 2);

            // Standalone CLI probe path also emits OCSF 6007 via run_probe_and_emit.
            let cli_cfg = DaemonConfig {
                pool_id: "pool-p".into(),
                nats_url: format!("nats://{}", broker.addr),
                replica_id: "cli-probe-rep".into(),
                ..DaemonConfig::default()
            };
            let (cli_report, delivery) = run_probe_and_emit(&cli_cfg, &broker.client, &req).await;
            assert!(cli_report.supported);
            let ack = delivery?;
            assert_eq!(ack.sequence, 3);
            assert!(!ack.duplicate);
            let cli_event = decode_event(&events_stream.get_raw_message(ack.sequence).await?)?;
            assert_eq!(cli_event["metadata"]["product"]["uid"], "cli-probe-rep");
            let reject = DaemonConfig {
                events_stream: "wrong".into(),
                ..cli_cfg.clone()
            };
            let (report, refused) = run_probe_and_emit(&reject, &broker.client, &req).await;
            assert!(report.supported);
            assert!(matches!(
                refused
                    .unwrap_err()
                    .downcast_ref::<jetstream_push::PublishError>(),
                Some(jetstream_push::PublishError::BrokerError { .. })
            ));
            assert_eq!(events_stream.info().await?.state.messages, 3);

            // Verify OCSF 600702 (Completed) & 600706 (Error) events with UUIDv7, observables, and gnmi-capabilities log_provider.
            let raw = events_stream.get_raw_message(1).await?;
            assert_eq!(raw.subject.as_str(), OCSF_EVENT_SUBJECT);
            let ev = decode_event(&raw)?;
            assert_eq!(ev["class_uid"], 6007);
            assert_eq!(ev["category_uid"], 6);
            assert_eq!(ev["activity_id"], 2);
            assert_eq!(ev["type_uid"], 600702);
            assert_eq!(ev["log_provider"], "gnmi-capabilities");
            assert_eq!(ev["severity"], "Informational");
            assert_eq!(
                uuid::Uuid::parse_str(ev["id"].as_str().unwrap())?.get_version_num(),
                7
            );
            assert!(ev["observables"].as_array().is_some_and(|a| !a.is_empty()));

            let raw2 = events_stream.get_raw_message(2).await?;
            let ev2 = decode_event(&raw2)?;
            assert_eq!(ev2["class_uid"], 6007);
            assert_eq!(ev2["category_uid"], 6);
            assert_eq!(ev2["activity_id"], 6);
            assert_eq!(ev2["type_uid"], 600706);
            assert_eq!(ev2["log_provider"], "gnmi-capabilities");
            assert_eq!(ev2["severity"], "Medium");
            let reg = SnapshotRegistry::new();
            let ctx = serviceradar_telemetry_writer::transforms::TransformContext {
                snapshots: &reg,
                starrocks_enabled: true,
                msg_idx: 0,
            };
            let mut arena = ScratchArena::with_defaults();
            let mut sinks = writer_sinks();
            let mut outputs = TransformOutputs::default();
            let view = MessageView {
                subject: raw.subject.as_str(),
                payload: &raw.payload,
                nats_msg_id: None,
                stream: "events",
                stream_seq: 1,
                ingest_identity: "",
                ingest_agent_id: "",
                ingest_partition: "",
                log_schema: None,
                content_type: None,
                otlp_signal: None,
                leaf_source: None,
                late_admission_grant: None,
                edge_transport_provenance: None,
                reply_to: None,
                ruleset_id: None,
                received_at_us: 1_800_000_000_000_000,
            };
            let outcome = transform_events(
                DatasetId::Events,
                &view,
                &ctx,
                &mut arena,
                &mut sinks,
                &mut outputs,
            )?;
            assert_eq!(outcome, TransformOutcome::Stored);
            Ok(())
        }))
        .await?
}

async fn wait_for_scans(stream: &mut jetstream::stream::Stream, count: u64) -> Result<()> {
    timeout(Duration::from_secs(5), async {
        loop {
            let stored = stream.info().await?.state.messages;
            ensure!(
                stored <= count,
                "duplicate scan event: {stored} for {count} probes"
            );
            if stored == count {
                return Ok(());
            }
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await?
}

struct DelayedCapabilitiesTarget {
    delay: Duration,
}

#[tonic::async_trait]
impl serviceradar_gnmi_collector::gnmi::g_nmi_server::GNmi for DelayedCapabilitiesTarget {
    async fn capabilities(
        &self,
        _: tonic::Request<serviceradar_gnmi_collector::gnmi::CapabilityRequest>,
    ) -> std::result::Result<
        tonic::Response<serviceradar_gnmi_collector::gnmi::CapabilityResponse>,
        tonic::Status,
    > {
        sleep(self.delay).await;
        Ok(tonic::Response::new(
            serviceradar_gnmi_collector::gnmi::CapabilityResponse {
                supported_models: vec![serviceradar_gnmi_collector::gnmi::ModelData {
                    name: "openconfig-interfaces".into(),
                    ..Default::default()
                }],
                supported_encodings: vec![
                    serviceradar_gnmi_collector::gnmi::Encoding::Proto as i32,
                ],
                g_nmi_version: "0.10.0".into(),
                ..Default::default()
            },
        ))
    }

    async fn get(
        &self,
        _: tonic::Request<serviceradar_gnmi_collector::gnmi::GetRequest>,
    ) -> std::result::Result<
        tonic::Response<serviceradar_gnmi_collector::gnmi::GetResponse>,
        tonic::Status,
    > {
        Err(tonic::Status::unimplemented("capabilities only"))
    }

    async fn set(
        &self,
        _: tonic::Request<serviceradar_gnmi_collector::gnmi::SetRequest>,
    ) -> std::result::Result<
        tonic::Response<serviceradar_gnmi_collector::gnmi::SetResponse>,
        tonic::Status,
    > {
        Err(tonic::Status::unimplemented("capabilities only"))
    }

    type SubscribeStream = std::pin::Pin<
        Box<
            dyn futures::Stream<
                    Item = std::result::Result<
                        serviceradar_gnmi_collector::gnmi::SubscribeResponse,
                        tonic::Status,
                    >,
                > + Send,
        >,
    >;

    async fn subscribe(
        &self,
        _: tonic::Request<tonic::Streaming<serviceradar_gnmi_collector::gnmi::SubscribeRequest>>,
    ) -> std::result::Result<tonic::Response<Self::SubscribeStream>, tonic::Status> {
        Err(tonic::Status::unimplemented("capabilities only"))
    }
}

#[tokio::test]
async fn probe_timeout_applies_per_step_not_shared_across_redeem_and_rpc() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let broker = Broker::start().await?;
        broker
            .js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["events.ocsf.>".into()],
                ..Default::default()
            })
            .await?;

        let key = rcgen::generate_simple_self_signed(vec!["localhost".into()])?;
        let identity = Identity::from_pem(key.cert.pem(), key.signing_key.serialize_pem());
        let ca_pem = key.cert.pem();
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await?;
        let target_addr = listener.local_addr()?;
        let server = tokio::spawn(
            Server::builder()
                .tls_config(tonic::transport::ServerTlsConfig::new().identity(identity))?
                .add_service(
                    serviceradar_gnmi_collector::gnmi::g_nmi_server::GNmiServer::new(
                        DelayedCapabilitiesTarget {
                            delay: Duration::from_millis(380),
                        },
                    ),
                )
                .serve_with_incoming(tokio_stream::wrappers::TcpListenerStream::new(listener)),
        );

        let redeem_calls = Arc::new(AtomicUsize::new(0));
        let redeem_calls_srv = Arc::clone(&redeem_calls);
        let mut redeem_sub = broker.client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        broker.client.flush().await?;
        let nats_srv = broker.client.clone();
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let req_json: serde_json::Value =
                    serde_json::from_slice(&msg.payload).expect("valid redeem request JSON");
                redeem_calls_srv.fetch_add(1, Ordering::SeqCst);
                sleep(Duration::from_millis(380)).await;
                let resp = RedeemedCredential {
                    ok: Some(true),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: req_json["grant_id"].as_str().map(str::to_owned),
                    device_uid: Some("switch/slow-probe".into()),
                    endpoint: Some(req_json["endpoint"].as_str().unwrap_or_default().into()),
                    expires_at: None,
                    username: Some("netops".into()),
                    password: Some("synthetic-secret-pw".into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: Some("localhost".into()),
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(5_000),
                    revoked: false,
                    error: None,
                };
                if let Some(reply) = msg.reply {
                    let _ = nats_srv
                        .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                        .await;
                }
            }
        });

        let cfg = DaemonConfig {
            pool_id: "pool-p".into(),
            nats_url: format!("nats://{}", broker.addr),
            replica_id: "probe-slow-rep".into(),
            ..DaemonConfig::default()
        };
        let req = ProbeRequest {
            schema: Some(PROBE_REQUEST_SCHEMA_V1.into()),
            pool_id: Some("pool-p".into()),
            endpoint: target_addr.to_string(),
            device_uid: Some("switch/slow-probe".into()),
            tls_mode: Some("verified_tls".into()),
            server_name: Some("localhost".into()),
            credential_grant_id: Some("grant-slow-1".into()),
            ca_pem: Some(ca_pem),
            // Each step (380ms redeem, 380ms RPC) fits in 600ms, while combined (~760ms) exceeds it.
            timeout_ms: Some(600),
        };
        let (report, delivery) = run_probe_and_emit(&cfg, &broker.client, &req).await;
        redeem_task.abort();
        server.abort();
        assert_eq!(redeem_calls.load(Ordering::SeqCst), 1);
        assert!(
            report.supported,
            "expected per-step timeout to succeed, got {:?}: {:?}",
            report.error_code, report.error_detail
        );
        assert!(report.error_code.is_none());
        delivery?;
        Ok(())
    })
    .await?
}

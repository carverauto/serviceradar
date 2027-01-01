// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[tokio::test]
async fn gnmidialout_worker_lifecycle_redeems_credentials_and_recovers_on_rotation() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(25), async {
        let broker = Broker::start().await?;
        let mut metrics_stream = broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into(), "metrics.optical.dom".into()],
                ..Default::default()
            })
            .await?;
        let _events_stream = broker
            .js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["events.ocsf.>".into()],
                ..Default::default()
            })
            .await?;
        let desired_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "serviceradar-gnmi-desired".into(),
                ..Default::default()
            })
            .await?;
        let _lease_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let cert_dir = tempfile::tempdir()?;
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;
        let cli_key = KeyPair::generate()?;
        let cli_cert = CertificateParams::new(vec!["leaf-worker.tunnel.example.com".into()])?
            .signed_by(&cli_key, &issuer)?;

        let ca_path = cert_dir.path().join("ca.pem");
        let srv_cert_path = cert_dir.path().join("srv.pem");
        let srv_key_path = cert_dir.path().join("srv.key");
        std::fs::write(&ca_path, ca_cert.pem())?;
        std::fs::write(&srv_cert_path, srv_cert.pem())?;
        std::fs::write(&srv_key_path, srv_key.serialize_pem())?;

        let listener_addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let dev_uid = "sr:synthetic-dialout-worker-01";
        let tunnel_target_id = "leaf-worker.tunnel.example.com";

        let mut desired = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-d".into(),
            partition_id: "rack.d".into(),
            device_uid: dev_uid.into(),
            connection_mode: TargetConnectMode::DialOutGrpctunnel,
            endpoint: String::new(),
            server_name: None,
            tunnel_target_id: Some(tunnel_target_id.into()),
            tls: None,
            ca_pem: None,
            profile: DesiredProfile {
                preset: Some(ProfilePreset::AiFabricFull),
                max_points: Some(16),
                max_age_ms: Some(50),
                ..Default::default()
            },
            block_id: Some(block_for_device(dev_uid)),
            enabled: true,
            credential_grant: Some(CredentialGrantRef {
                grant_id: "grant-do-1".into(),
                secret_ref: Some("cred:do-1".into()),
                purpose: Some("gnmi_subscribe".into()),
                expires_at: None,
            }),
        };
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        // Mock credential responder that rotates password on grant-do-2 to trigger Subscribe reopen on live tunnel.
        let mut redeem_sub = broker.client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let nats_srv = broker.client.clone();
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let req_json: serde_json::Value =
                    serde_json::from_slice(&msg.payload).expect("redeem JSON");
                let grant_id = req_json["grant_id"].as_str().unwrap_or_default().to_owned();
                let pass = if grant_id == "grant-do-2" {
                    "rotated-secret-pw"
                } else {
                    "initial-secret-pw"
                };
                let resp = RedeemedCredential {
                    ok: Some(true),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: Some(grant_id),
                    device_uid: Some(dev_uid.into()),
                    endpoint: Some(String::new()),
                    expires_at: None,
                    username: Some("netops".into()),
                    password: Some(pass.into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: None,
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(10_000),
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

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let shutdown_ctrl = shutdown_tx.clone();
        let cfg = DaemonConfig {
            pool_id: "pool-d".into(),
            replica_id: "collector-d1".into(),
            nats_url: format!("nats://{}", broker.addr),
            desired_bucket: "serviceradar-gnmi-desired".into(),
            lease_bucket: "gnmi_block_leases".into(),
            metrics_stream: "metrics".into(),
            partition: "rack.d".into(),
            workers: 1,
            dialout_listen_addr: Some(listener_addr),
            dialout_ca_file: Some(ca_path.to_string_lossy().into_owned()),
            dialout_cert_file: Some(srv_cert_path.to_string_lossy().into_owned()),
            dialout_key_file: Some(srv_key_path.to_string_lossy().into_owned()),
            lease_ttl: Duration::from_secs(10),
            lease_renew_interval: Duration::from_secs(2),
            shutdown_drain_timeout: Duration::from_secs(3),
            self_telemetry_interval: Duration::from_secs(30),
            ..DaemonConfig::default()
        };
        let daemon_handle = std::thread::spawn(move || {
            CollectorDaemon::run_with_shutdown(cfg, shutdown_tx, shutdown_rx)
        });

        // Connect switch mTLS client once listener is up and lease is acquired.
        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(cli_cert.pem(), cli_key.serialize_pem()));
        let tunnel_ch: Channel = timeout(Duration::from_secs(10), async {
            loop {
                if let Ok(ch) = Endpoint::from_shared(format!("https://{listener_addr}"))?
                    .tls_config(client_tls.clone())?
                    .connect()
                    .await
                {
                    break Ok::<_, anyhow::Error>(ch);
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        let mut tunnel_client = TunnelClient::new(tunnel_ch);
        let (reg_tx, reg_rx) = mpsc::channel::<RegisterOp>(16);
        let mut reg_stream = tunnel_client
            .register(ReceiverStream::new(reg_rx))
            .await?
            .into_inner();

        let tag = timeout(Duration::from_secs(10), async {
            loop {
                reg_tx
                    .send(RegisterOp {
                        registration: Some(Registration::Target(Target {
                            op: TargetOp::Add as i32,
                            accept: false,
                            target: tunnel_target_id.into(),
                            target_type: "GNMI_GNOI".into(),
                            error: String::new(),
                        })),
                    })
                    .await?;
                let resp = reg_stream.message().await?.expect("register resp");
                if let Some(Registration::Target(t)) = resp.registration
                    && t.accept
                {
                    let sess = reg_stream.message().await?.expect("session resp");
                    if let Some(Registration::Session(s)) = sess.registration {
                        break Ok::<_, anyhow::Error>(s.tag);
                    }
                }
                sleep(Duration::from_millis(100)).await;
            }
        })
        .await??;

        let (data_tx, data_rx) = mpsc::channel::<Data>(64);
        data_tx
            .send(Data {
                tag,
                data: Bytes::new(),
                close: false,
            })
            .await?;
        let mut tunnel_data_stream = tunnel_client
            .tunnel(ReceiverStream::new(data_rx))
            .await?
            .into_inner();

        let (switch_io, bridge_io) = tokio::io::duplex(256 * 1024);
        let bridge_handle = tokio::spawn(async move {
            let (mut reader, mut writer) = tokio::io::split(bridge_io);
            let mut buf = vec![0u8; 16 * 1024];
            loop {
                tokio::select! {
                    msg = tunnel_data_stream.message() => match msg {
                        Ok(Some(d)) => {
                            if !d.data.is_empty() && writer.write_all(&d.data).await.is_err() {
                                break;
                            }
                            if d.close {
                                let _ = writer.shutdown().await;
                                break;
                            }
                        }
                        _ => break,
                    },
                    n = reader.read(&mut buf) => match n {
                        Ok(0) | Err(_) => {
                            let _ = data_tx.send(Data { tag, data: Bytes::new(), close: true }).await;
                            break;
                        }
                        Ok(n) => {
                            if data_tx.send(Data { tag, data: Bytes::copy_from_slice(&buf[..n]), close: false }).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
        });

        let sub_calls = Arc::new(AtomicUsize::new(0));
        let sub_calls_srv = Arc::clone(&sub_calls);
        let gnmi_srv_task = tokio::spawn(async move {
            struct DuplexConn(tokio::io::DuplexStream);
            impl tonic::transport::server::Connected for DuplexConn {
                type ConnectInfo = ();
                fn connect_info(&self) -> Self::ConnectInfo {}
            }
            impl tokio::io::AsyncRead for DuplexConn {
                fn poll_read(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                    buf: &mut tokio::io::ReadBuf<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_read(cx, buf)
                }
            }
            impl tokio::io::AsyncWrite for DuplexConn {
                fn poll_write(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                    buf: &[u8],
                ) -> std::task::Poll<std::io::Result<usize>> {
                    std::pin::Pin::new(&mut self.0).poll_write(cx, buf)
                }
                fn poll_flush(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_flush(cx)
                }
                fn poll_shutdown(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_shutdown(cx)
                }
            }
            let incoming = tokio_stream::once(Ok::<_, std::io::Error>(DuplexConn(switch_io)));
            let _ = Server::builder()
                .add_service(peer::make_gnmi_service_counted(
                    peer::Scenario::AiFabricFull,
                    sub_calls_srv,
                ))
                .serve_with_incoming(incoming)
                .await;
        });

        // Wait for initial dial-out Subscribe + metrics storage.
        timeout(Duration::from_secs(10), async {
            loop {
                if sub_calls.load(Ordering::SeqCst) >= 1
                    && metrics_stream.info().await?.state.messages >= 1
                {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        // Profile update (sample interval) on the live dial-out target restarts Subscribe
        // while keeping the underlying mTLS HTTP/2 tunnel open (TunnelCloseGuard disarmed).
        desired.revision = 2;
        desired.profile.sample_interval_ms = Some(200);
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        timeout(Duration::from_secs(10), async {
            loop {
                if sub_calls.load(Ordering::SeqCst) >= 2 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;
        assert!(
            !bridge_handle.is_finished(),
            "live dial-out tunnel must stay open across profile update"
        );

        // Rotate credential material via KV -> dial-out worker reopens Subscribe on the live tunnel.
        desired.revision = 3;
        desired.credential_grant = Some(CredentialGrantRef {
            grant_id: "grant-do-2".into(),
            secret_ref: Some("cred:do-2".into()),
            purpose: Some("gnmi_subscribe".into()),
            expires_at: None,
        });
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        timeout(Duration::from_secs(10), async {
            loop {
                if sub_calls.load(Ordering::SeqCst) >= 3 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        // Changing server_name while keeping tunnel_target_id must close the live tunnel
        // instead of reusing the channel for the replacement target identity.
        desired.revision = 4;
        desired.server_name = Some("replacement-leaf.tunnel".into());
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        timeout(Duration::from_secs(5), bridge_handle)
            .await
            .context("changing server_name must close the existing dial-out tunnel")??;
        assert_eq!(
            sub_calls.load(Ordering::SeqCst),
            3,
            "old dial-out peer must not receive replacement Subscribe after server_name change"
        );

        let _ = shutdown_ctrl.send(true);
        let _ = tokio::task::spawn_blocking(move || daemon_handle.join()).await?;
        gnmi_srv_task.abort();
        redeem_task.abort();
        Ok(())
    })
    .await?
}

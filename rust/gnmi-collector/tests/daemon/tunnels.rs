// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[tokio::test]
async fn gnmidialout_grpctunnel_mtls_gates_on_lease_and_streams_reverse_subscribe() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let broker = Broker::start().await?;
        let mut metrics_stream = broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into(), "metrics.optical.dom".into()],
                ..Default::default()
            })
            .await?;
        let publisher = Publisher::connect(PublisherConfig::plain(broker.addr))
            .await
            .map_err(anyhow::Error::msg)?;

        // Generate synthetic mTLS CA + server cert + client cert.
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;
        let cli_key = KeyPair::generate()?;
        let cli_cert = CertificateParams::new(vec!["leaf01.tunnel.example.com".into()])?
            .signed_by(&cli_key, &issuer)?;
        let other_key = KeyPair::generate()?;
        let other_cert = CertificateParams::new(vec!["other-leaf.tunnel.example.com".into()])?
            .signed_by(&other_key, &issuer)?;

        let dialout_tls = DialOutTlsConfig {
            client_ca_pem: ca_cert.pem().into_bytes(),
            server_cert_pem: srv_cert.pem().into_bytes(),
            server_key_pem: srv_key.serialize_pem().into_bytes(),
        };

        let listener_addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let target_index = Arc::new(DialOutTargetIndex::new());
        let (worker_tx, mut worker_rx) = mpsc::channel::<DialOutArrival>(16);
        let (stop_tx, stop_rx) = watch::channel(false);

        let dev_uid = "sr:synthetic-dialout-01";
        let tunnel_target_id = "leaf01.tunnel.example.com";
        let block = block_for_device(dev_uid);

        let dialout_desired = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-a".into(),
            partition_id: "rack.a".into(),
            device_uid: dev_uid.into(),
            connection_mode: TargetConnectMode::DialOutGrpctunnel,
            endpoint: String::new(),
            server_name: None,
            tunnel_target_id: Some(tunnel_target_id.into()),
            tls: None,
            ca_pem: None,
            profile: DesiredProfile {
                preset: Some(ProfilePreset::AiFabricFull),
                ..Default::default()
            },
            block_id: Some(block),
            enabled: true,
            credential_grant: None,
        };
        target_index.upsert("pool.pool-a.target.dialout-01", &dialout_desired);

        let server_task = tokio::spawn(run_dialout_listener(
            listener_addr,
            dialout_tls,
            Arc::clone(&lease_mask),
            Arc::clone(&target_index),
            vec![worker_tx],
            stop_rx,
        ));
        sleep(Duration::from_millis(50)).await;

        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(cli_cert.pem(), cli_key.serialize_pem()));
        let tunnel_ch: Channel = Endpoint::from_shared(format!("https://{listener_addr}"))?
            .tls_config(client_tls)?
            .connect()
            .await?;

        let mut tunnel_client = TunnelClient::new(tunnel_client_channel(tunnel_ch.clone()));
        let (reg_tx, reg_rx) = mpsc::channel::<RegisterOp>(16);
        let mut reg_stream = tunnel_client
            .register(ReceiverStream::new(reg_rx))
            .await?
            .into_inner();

        // 0. Unknown tunnel_target_id MUST be rejected even if local lease exists.
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: "unknown-tunnel-id".into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let resp0 = reg_stream.message().await?.expect("unknown response");
        match resp0.registration {
            Some(Registration::Target(t)) => assert!(!t.accept, "unknown tunnel_target_id must be rejected"),
            other => panic!("unexpected registration {other:?}"),
        }

        // 1. Without local lease ownership -> Target Add MUST be rejected (accept=false) & NO arrival!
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
        let resp1 = reg_stream.message().await?.expect("target response");
        match resp1.registration {
            Some(Registration::Target(t)) => assert!(!t.accept, "unleased target must be rejected"),
            other => panic!("unexpected registration {other:?}"),
        }
        assert!(worker_rx.try_recv().is_err());

        // 2. Unauthorized client cert signed by same CA is rejected on Register even when leased.
        lease_mask.set_for(block, Duration::from_secs(30));
        let other_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(
                other_cert.pem(),
                other_key.serialize_pem(),
            ));
        let other_ch: Channel = Endpoint::from_shared(format!("https://{listener_addr}"))?
            .tls_config(other_tls)?
            .connect()
            .await?;
        let mut other_client = TunnelClient::new(other_ch);
        let (oreg_tx, oreg_rx) = mpsc::channel::<RegisterOp>(8);
        let mut oreg_stream = other_client
            .register(ReceiverStream::new(oreg_rx))
            .await?
            .into_inner();
        oreg_tx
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
        let oresp = oreg_stream.message().await?.expect("unauth target resp");
        match oresp.registration {
            Some(Registration::Target(t)) => {
                assert!(!t.accept, "wrong SAN peer must be rejected")
            }
            other => panic!("unexpected registration {other:?}"),
        }

        // 2b. Expired lease rejects registration even without explicit clear().
        lease_mask.set_for(block, Duration::from_millis(10));
        sleep(Duration::from_millis(25)).await;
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
        let exp_resp = reg_stream.message().await?.expect("expired lease resp");
        match exp_resp.registration {
            Some(Registration::Target(t)) => {
                assert!(!t.accept, "expired block lease must reject dial-out")
            }
            other => panic!("unexpected registration {other:?}"),
        }

        // 2c. Deleting desired target between Register and Tunnel fails closed on Tunnel.
        lease_mask.set_for(block, Duration::from_secs(30));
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
        let _ = reg_stream.message().await?.expect("target accept");
        let stale_sess = reg_stream.message().await?.expect("session request");
        let stale_tag = match stale_sess.registration {
            Some(Registration::Session(s)) => s.tag,
            other => panic!("expected Session request, got {other:?}"),
        };
        target_index.remove_by_key("pool.pool-a.target.dialout-01");
        let (stx, srx) = mpsc::channel::<Data>(4);
        stx.send(Data {
            tag: stale_tag,
            data: Bytes::new(),
            close: false,
        })
        .await?;
        assert!(
            tunnel_client.tunnel(ReceiverStream::new(srx)).await.is_err(),
            "deleted target between Register and Tunnel must fail closed"
        );
        target_index.upsert("pool.pool-a.target.dialout-01", &dialout_desired);

        // 3. Re-add on lease owner -> Session tag issued -> open Tunnel -> resolved device_uid + reverse Subscribe!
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
        let resp2 = reg_stream.message().await?.expect("target accept");
        match resp2.registration {
            Some(Registration::Target(t)) => assert!(t.accept, "leased target must be accepted"),
            other => panic!("unexpected registration {other:?}"),
        }
        let session_op = reg_stream.message().await?.expect("session request");
        let tag = match session_op.registration {
            Some(Registration::Session(s)) => s.tag,
            other => panic!("expected Session request, got {other:?}"),
        };

        // Switch opens Tunnel stream and attaches synthetic gNMI server over duplex stream.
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
                .add_service(peer::make_gnmi_service(peer::Scenario::AiFabricFull))
                .serve_with_incoming(incoming)
                .await;
        });

        let arrival = worker_rx.recv().await.expect("dialout arrival");
        assert_eq!(arrival.device_uid, dev_uid);

        let compiled =
            CompiledProfile::from_preset(ProfilePreset::AiFabricFull, Duration::from_secs(1))?;
        let route =
            serviceradar_gnmi_collector::batch::Route::new("rack.a", "collector-1", dev_uid)
                .map_err(anyhow::Error::msg)?;
        let channel = attach_dialout_channel(
            arrival.tunnel_io,
            compiled.stream_window_bytes,
            compiled.connection_window_bytes,
        )
        .await?;
        let mut sub = Subscription::open_on_channel(
            channel,
            None,
            route,
            compiled,
            Duration::from_secs(5),
        )
        .await?;

        let mut stored_batches = 0usize;
        for _ in 0..8 {
            match sub.step(&publisher, "metrics").await? {
                Event::Stored { .. } => stored_batches += 1,
                Event::Synchronized => break,
                Event::NotificationEvent { .. } | Event::Gap { .. } => {}
            }
        }
        assert!(stored_batches >= 1);
        assert!(metrics_stream.info().await?.state.messages >= 1);

        let _ = stop_tx.send(true);
        sub.close(&publisher);
        gnmi_srv_task.abort();
        bridge_handle.abort();
        server_task.abort();
        Ok(())
    })
    .await?
}

fn tunnel_client_channel(ch: Channel) -> Channel {
    ch
}

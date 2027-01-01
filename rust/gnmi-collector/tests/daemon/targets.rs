// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

#[tokio::test]
async fn desired_watcher_credential_renewal_revocation_and_ai_fabric_pipeline() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(30), async {
        let broker = Broker::start().await?;
        let mut metrics_stream = broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into(), "metrics.optical.dom".into()],
                ..Default::default()
            })
            .await?;
        let mut events_stream = broker
            .js
            .create_stream(stream::Config {
                // Store real events but withhold their PubAcks until the worker
                // has renewed a lease and stored another metrics batch.
                name: "events".into(),
                no_ack: true,
                subjects: vec!["events.ocsf.>".into()],
                ..Default::default()
            })
            .await?;
        let mut attempts = broker.client.subscribe(OCSF_EVENT_SUBJECT).await?;
        broker.client.flush().await?;
        let desired_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "serviceradar-gnmi-desired".into(),
                ..Default::default()
            })
            .await?;
        let lease_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let (push_tx, push_rx) = mpsc::unbounded_channel();
        let target = peer::start_scenario(peer::Scenario::AiFabricPush(Arc::new(
            std::sync::Mutex::new(Some(push_rx)),
        )))
        .await?;

        // Mock credential redemption responder validating Core C1 request shape,
        // allowing uninterrupted renewals for the first 3 calls, and revoking on the 4th.
        let redeem_calls = Arc::new(AtomicUsize::new(0));
        let redeem_calls_srv = Arc::clone(&redeem_calls);
        let saw_grant_2 = Arc::new(AtomicUsize::new(0));
        let saw_grant_2_srv = Arc::clone(&saw_grant_2);
        let mut redeem_sub = broker.client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let nats_srv = broker.client.clone();
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let req_json: serde_json::Value =
                    serde_json::from_slice(&msg.payload).expect("valid redeem request JSON");
                assert_eq!(req_json["component_id"], "collector-1");
                assert_eq!(req_json["pool_id"], "pool-a");
                assert_eq!(req_json["device_uid"], "device/ai-1");
                if req_json["grant_id"] == "grant-ai-2" {
                    saw_grant_2_srv.fetch_add(1, Ordering::SeqCst);
                }
                let count = redeem_calls_srv.fetch_add(1, Ordering::SeqCst) + 1;
                let resp = RedeemedCredential {
                    ok: Some(count < 4),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: req_json["grant_id"].as_str().map(str::to_owned),
                    device_uid: Some("device/ai-1".into()),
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
                    ttl_ms: Some(1_200),
                    revoked: count >= 4,
                    error: None,
                };
                if let Some(reply) = msg.reply {
                    let _ = nats_srv
                        .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                        .await;
                }
            }
        });

        let ca_pem = target.ca_pem.clone();
        let mut desired = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-a".into(),
            partition_id: "rack.a".into(),
            device_uid: "device/ai-1".into(),
            connection_mode: TargetConnectMode::DialIn,
            endpoint: target.addr.to_string(),
            server_name: Some("localhost".into()),
            tunnel_target_id: None,
            tls: Some(TlsSpec {
                mode: "verified_tls".into(),
                ca_pem_ref: Some("platform-trust-roots".into()),
                ca_pem: Some(ca_pem),
                require_alpn_h2: true,
            }),
            ca_pem: None,
            profile: DesiredProfile {
                profile_id: Some("prof-1".into()),
                name: Some("ai-fabric-full".into()),
                preset: Some(ProfilePreset::AiFabricFull),
                sample_interval_ms: Some(500),
                max_points: Some(16),
                max_bytes: Some(64 * 1024),
                max_age_ms: Some(50),
                ..Default::default()
            },
            block_id: Some(block_for_device("device/ai-1")),
            enabled: true,
            credential_grant: Some(CredentialGrantRef {
                grant_id: "grant-ai-1".into(),
                secret_ref: Some("cred:synthetic-1".into()),
                purpose: Some("gnmi_subscribe".into()),
                expires_at: Some("2026-12-29T04:30:00Z".into()),
            }),
        };
        desired_kv
            .put(
                "pool.pool-a.target.device-ai-1",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let shutdown_tx_ctrl = shutdown_tx.clone();
        let cfg = DaemonConfig {
            pool_id: "pool-a".into(),
            replica_id: "collector-1".into(),
            nats_url: format!("nats://{}", broker.addr),
            desired_bucket: "serviceradar-gnmi-desired".into(),
            lease_bucket: "gnmi_block_leases".into(),
            metrics_stream: "metrics".into(),
            partition: "rack.a".into(),
            workers: 1,
            lease_ttl: Duration::from_secs(10),
            lease_renew_interval: Duration::from_millis(800),
            shutdown_drain_timeout: Duration::from_secs(3),
            self_telemetry_interval: Duration::from_millis(250),
            ..DaemonConfig::default()
        };
        let daemon_handle = std::thread::spawn(move || {
            CollectorDaemon::run_with_shutdown(cfg, shutdown_tx, shutdown_rx)
        });

        // Wait for initial redemption + batch publication.
        timeout(Duration::from_secs(10), async {
            loop {
                if metrics_stream.info().await?.state.messages >= 1
                    && redeem_calls.load(Ordering::SeqCst) >= 1
                {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        let first = attempts.next().await.context("missing initial event")?;
        let lease_key = block_lease_key("pool-a", desired.block_id());
        let initial = lease_kv.entry(&lease_key).await?.context("missing initial lease")?;
        let before_renewal_msgs = metrics_stream.info().await?.state.messages;
        desired.revision = 2;
        desired.credential_grant = Some(CredentialGrantRef {
            grant_id: "grant-ai-2".into(),
            secret_ref: Some("cred:synthetic-1".into()),
            purpose: Some("gnmi_subscribe".into()),
            expires_at: Some("2026-12-29T04:45:00Z".into()),
        });
        desired_kv
            .put(
                "pool.pool-a.target.device-ai-1",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        // Wait for KV grant renewal (call 2), then push a post-renewal update on the SAME stream
        // and verify only ONE Subscribe RPC occurred across renewal!
        timeout(Duration::from_secs(10), async {
            loop {
                if saw_grant_2.load(Ordering::SeqCst) >= 1 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(30)).await;
            }
        })
        .await??;
        const POST_RENEWAL_TS_NS: i64 = 1_800_000_000_000_009_999;
        const POST_RENEWAL_IN_ERRORS: u64 = 777;
        let before_renewal_seq = metrics_stream.info().await?.state.last_sequence;
        let _ = push_tx.send(peer::ai_fabric_sample_notification_with_ts(
            POST_RENEWAL_TS_NS,
            POST_RENEWAL_IN_ERRORS,
        ));
        let mut next_seq = before_renewal_seq + 1;
        let post_renewal_seq = timeout(Duration::from_secs(10), async {
            loop {
                let last_seq = metrics_stream.info().await?.state.last_sequence;
                while next_seq <= last_seq {
                    let raw = metrics_stream.get_raw_message(next_seq).await?;
                    let seq = next_seq;
                    next_seq += 1;
                    if !raw.subject.as_str().contains("ZGV2aWNlL2FpLTE") {
                        continue;
                    }
                    let batch = <serviceradar_metric_proto::MetricBatch as prost::Message>::decode(
                        raw.payload.as_ref(),
                    )?;
                    assert_eq!(
                        raw.headers.get("Nats-Msg-Id").map(|v| v.as_str()),
                        Some(batch.ingress_id.as_str())
                    );
                    let matched = batch.metrics.iter().any(|metric| {
                        metric.name == "gnmi.interface.in_errors"
                            && metric.points.iter().any(|point| {
                                point.raw_value == POST_RENEWAL_IN_ERRORS.to_string()
                                    && point.observed_at_unix_nano == POST_RENEWAL_TS_NS as u64
                                    && point
                                        .attributes
                                        .iter()
                                        .any(|a| a.key == "interface" && a.value == "Ethernet1/1")
                            })
                    });
                    if matched {
                        return Ok::<_, anyhow::Error>(seq);
                    }
                }
                sleep(Duration::from_millis(30)).await;
            }
        })
        .await??;
        assert!(post_renewal_seq > before_renewal_msgs);
        assert!(
            events_stream.info().await?.config.no_ack,
            "post-renewal device batch must be stored before event ACKs are restored"
        );
        assert_eq!(
            target.subscribe_calls.load(Ordering::SeqCst),
            1,
            "in-place credential renewal with unchanged material must keep a single Subscribe stream open"
        );

        // An unacknowledged event must not serialize the subscription, its
        // credential renewal, lease reconciliation or the metric publisher.
        let repeated = timeout(Duration::from_secs(6), async {
            while let Some(msg) = attempts.next().await {
                if msg.payload == first.payload {
                    return Some(msg);
                }
            }
            None
        }).await?.context("missing retry while ACKs withheld")?;
        assert_eq!(first.headers, repeated.headers);
        assert_ne!(first.reply, repeated.reply);
        timeout(Duration::from_secs(6), async {
            loop {
                let entry = lease_kv.entry(&lease_key).await?.context("missing active lease")?;
                if entry.revision > initial.revision {
                    let record: serviceradar_gnmi_collector::leases::BlockLeaseRecord =
                        serde_json::from_slice(&entry.value)?;
                    assert!(!record.handoff_requested);
                    break Ok::<_,anyhow::Error>(());
                }
                sleep(Duration::from_millis(30)).await;
            }
        }).await??;
        let mut event_config = events_stream.info().await?.config.clone();
        assert!(event_config.no_ack);
        event_config.no_ack = false;
        assert!(!broker.js.update_stream(event_config).await?.config.no_ack);

        // Wait for proactive timer renewal (call 3) and revocation (call 4).
        timeout(Duration::from_secs(15), async {
            loop {
                let e_count = events_stream.info().await?.state.messages;
                let redeems = redeem_calls.load(Ordering::SeqCst);
                if e_count >= 2 && redeems >= 4 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        // Validate every published MetricBatch through telemetry-writer §5!
        let reg = SnapshotRegistry::new();
        let ctx = serviceradar_telemetry_writer::transforms::TransformContext {
            snapshots: &reg,
            starrocks_enabled: true,
            msg_idx: 0,
        };
        let mut arena = ScratchArena::with_defaults();
        let m_info = metrics_stream.info().await?;
        let mut saw_ai_fabric = false;
        let mut saw_new_ai_fabric = false;
        for seq in 1..=m_info.state.last_sequence {
            if let Ok(raw) = metrics_stream.get_raw_message(seq).await {
                let mut sinks = writer_sinks();
                let mut outputs = TransformOutputs::default();
                let view = MessageView {
                    subject: raw.subject.as_str(),
                    payload: &raw.payload,
                    nats_msg_id: raw.headers.get("Nats-Msg-Id").map(|v| v.as_str()),
                    stream: "metrics",
                    stream_seq: seq,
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
                let outcome = transform_metrics(&view, &ctx, &mut arena, &mut sinks, &mut outputs)?;
                if raw.subject.as_str() == "metrics.optical.dom" {
                    assert_eq!(outcome, TransformOutcome::AckUnstored);
                    let dom = <serviceradar_metric_proto::MetricBatch as prost::Message>::decode(raw.payload)?;
                    assert_eq!(dom.metrics.len(), 1);
                    assert_eq!(dom.metrics[0].name, "gnmi.transceiver.tx_power");
                    continue;
                }
                assert_eq!(outcome, TransformOutcome::Stored);
                if raw.subject.as_str().contains("ZGV2aWNlL2FpLTE") {
                    saw_ai_fabric = true;
                    saw_new_ai_fabric |= seq > before_renewal_msgs;
                }
            }
        }
        assert!(
            saw_ai_fabric,
            "expected AiFabricFull batch in metrics stream"
        );

        assert!(saw_new_ai_fabric, "expected a new device batch after credential renewal");

        // Pass the exact stored bytes through the writer.
        let e_info = events_stream.info().await?;
        let mut saw_4001 = false;
        let mut saw_1008 = false;
        for seq in 1..=e_info.state.last_sequence {
            {
                let raw = events_stream.get_raw_message(seq).await?;
                assert_eq!(raw.subject.as_str(), OCSF_EVENT_SUBJECT);
                let val = decode_event(&raw)?;
                let parsed_id = uuid::Uuid::parse_str(val["id"].as_str().unwrap())?;
                assert_eq!(parsed_id.get_version_num(), 7, "OCSF id must be UUIDv7");
                assert_eq!(val["log_provider"], "gnmi-collector");
                assert!(val["severity"].as_str().is_some_and(|s| !s.is_empty()));
                assert!(
                    val["observables"].as_array().is_some_and(|a| !a.is_empty()),
                    "OCSF event must include observables"
                );
                if val["class_uid"] == 4001 {
                    saw_4001 = true;
                }
                if val["class_uid"] == 1008 {
                    saw_1008 = true;
                }
                let mut sinks = writer_sinks();
                let mut outputs = TransformOutputs::default();
                let view = MessageView {
                    subject: raw.subject.as_str(),
                    payload: &raw.payload,
                    nats_msg_id: None,
                    stream: "events",
                    stream_seq: seq,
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
            }
        }
        assert!(
            saw_4001 && saw_1008,
            "expected both 4001 and 1008 OCSF events"
        );

        // Graceful shutdown closes sessions and writes handoff_requested: true in gnmi_block_leases.
        let _ = shutdown_tx_ctrl.send(true);
        tokio::task::spawn_blocking(move || daemon_handle.join())
            .await?
            .expect("collector thread panicked")?;
        let block = desired.block_id();
        let lease_entry = lease_kv
            .entry(block_lease_key("pool-a", block))
            .await?
            .expect("lease entry present");
        let record: serviceradar_gnmi_collector::leases::BlockLeaseRecord =
            serde_json::from_slice(&lease_entry.value)?;
        assert!(
            record.handoff_requested,
            "shutdown must release lease handoff"
        );
        redeem_task.abort();
        Ok(())
    })
    .await?
}

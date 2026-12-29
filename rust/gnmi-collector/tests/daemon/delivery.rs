// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use jetstream_push::PublishError;

fn config(broker: &Broker) -> DaemonConfig {
    DaemonConfig {
        pool_id: "pool-probe".into(),
        nats_url: format!("nats://{}", broker.addr),
        replica_id: "probe-test".into(),
        ..DaemonConfig::default()
    }
}

// A negative scan uses the same delivery path and needs no endpoint or DNS.
fn failed_probe() -> ProbeRequest {
    ProbeRequest {
        schema: Some(PROBE_REQUEST_SCHEMA_V1.into()),
        endpoint: "127.0.0.1:9339".into(),
        device_uid: Some("device/probe".into()),
        ca_pem: Some("invalid test CA".into()),
        ..Default::default()
    }
}

#[tokio::test]
async fn lost_storage_reply_retries_identical_scan_and_jetstream_deduplicates() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let broker = Broker::start().await?;
        let mut stream = broker
            .js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["accepted.scan".into()],
                ..Default::default()
            })
            .await?;
        let mut requests = broker.client.subscribe(OCSF_EVENT_SUBJECT).await?;
        broker.client.flush().await?;
        let cfg = config(&broker);
        let mut req = failed_probe();
        // Force the publisher's owned, vectored payload path on both attempts.
        req.device_uid = Some("s".repeat(jetstream_push::INLINE_PAYLOAD_LIMIT));

        // Submit both attempts to the real stream. Lose the first PubAck on
        // its way back from storage, then relay the broker's duplicate reply.
        let relay = async {
            let first = requests.next().await.context("missing first scan")?;
            assert!(first.payload.len() > jetstream_push::INLINE_PAYLOAD_LIMIT);
            let headers = first.headers.context("missing headers")?;
            let decoded = addon_sdk::ocsf::decode(&first.payload)?;
            assert_eq!(decoded["class_uid"], 6007);
            assert_eq!(decoded["activity_id"], 6);
            assert_eq!(headers.get("Nats-Msg-Id").unwrap().as_str(), decoded["id"]);
            assert_eq!(
                headers.get("Nats-Expected-Stream").unwrap().as_str(),
                "events"
            );
            let ack = broker
                .client
                .request_with_headers("accepted.scan", headers.clone(), first.payload.clone())
                .await?;
            let raw: serde_json::Value = serde_json::from_slice(&ack.payload)?;
            assert_eq!(raw["seq"], 1);
            assert_ne!(raw["duplicate"], true);

            let retry = requests.next().await.context("missing retry")?;
            assert_ne!(first.reply, retry.reply);
            assert_eq!(first.payload, retry.payload);
            assert_eq!(retry.headers.as_ref(), Some(&headers));
            let duplicate = broker
                .client
                .request_with_headers("accepted.scan", headers, retry.payload)
                .await?;
            broker
                .client
                .publish(
                    retry.reply.context("missing reply subject")?,
                    duplicate.payload,
                )
                .await?;
            Ok::<_, anyhow::Error>(first.payload)
        };
        let ((report, delivery), first) =
            tokio::join!(run_probe_and_emit(&cfg, &broker.client, &req), relay);
        assert!(!report.supported);
        let stored = first?;
        let ack = delivery?;
        assert!(ack.duplicate);
        assert_eq!(ack.sequence, 1);
        assert_eq!(stream.info().await?.state.messages, 1);
        assert_eq!(stream.get_raw_message(1).await?.payload, stored);
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn only_a_matching_storage_reply_with_a_positive_sequence_counts() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let broker = Broker::start().await?;
        let mut requests = broker.client.subscribe(OCSF_EVENT_SUBJECT).await?;
        broker.client.flush().await?;
        let cfg = DaemonConfig {
            nats_domain: Some("near".into()),
            ..config(&broker)
        };
        let req = failed_probe();
        // These are NATS PubAck protocol frames. Event data is always protobuf.
        for (ack, accepted) in [
            (r#"{"stream":"events","domain":"far","seq":1}"#, false),
            (r#"{"stream":"events","seq":1}"#, false),
            (r#"{"stream":"other","domain":"near","seq":1}"#, false),
            (r#"{"stream":"events","domain":"near","seq":0}"#, false),
            (r#"{"stream":"events","domain":"near","seq":42}"#, true),
        ] {
            let relay = async {
                let msg = requests.next().await.context("missing scan")?;
                broker
                    .client
                    .publish(msg.reply.context("missing inbox")?, ack.into())
                    .await?;
                Ok::<_, anyhow::Error>(())
            };
            let ((report, result), sent) =
                tokio::join!(run_probe_and_emit(&cfg, &broker.client, &req), relay);
            sent?;
            assert!(!report.supported);
            if accepted {
                assert_eq!(result?.sequence, 42);
            } else {
                let error = result.unwrap_err();
                assert!(
                    matches!(
                        error.downcast_ref::<PublishError>(),
                        Some(PublishError::UnexpectedAck | PublishError::Protocol(_))
                    ),
                    "unexpected error for {ack}: {error:#}"
                );
            }
        }
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn exhausted_storage_attempts_are_bounded_and_reported() -> Result<()> {
    install_aws_lc();
    let broker = Broker::start().await?;
    let mut requests = broker.client.subscribe(OCSF_EVENT_SUBJECT).await?;
    broker.client.flush().await?;
    let cfg = config(&broker);
    let req = failed_probe();
    let (report, result) = timeout(
        Duration::from_secs(6),
        run_probe_and_emit(&cfg, &broker.client, &req),
    )
    .await?;
    assert!(!report.supported);
    let error = result.unwrap_err();
    assert!(
        matches!(
            error.downcast_ref::<PublishError>(),
            Some(PublishError::Timeout)
        ),
        "unexpected error: {error:#}"
    );
    broker.client.flush().await?;
    let mut attempts = Vec::new();
    while let Ok(Some(msg)) = timeout(Duration::from_millis(100), requests.next()).await {
        attempts.push(msg.payload);
    }
    assert_eq!(attempts.len(), 3);
    assert!(attempts.iter().all(|bytes| *bytes == attempts[0]));
    Ok(())
}

#[tokio::test]
async fn responder_returns_control_replies_while_scans_await_acks() -> Result<()> {
    install_aws_lc();
    tokio::task::LocalSet::new()
        .run_until(timeout(Duration::from_secs(10), async {
            let broker = Broker::start().await?;
            let cfg = config(&broker);
            let subject = probe_subject(&cfg.pool_id);
            let sub = broker
                .client
                .queue_subscribe(subject.clone(), probe_queue_group(&cfg.pool_id))
                .await?;
            let mut scans = broker.client.subscribe(OCSF_EVENT_SUBJECT).await?;
            let inbox = broker.client.new_inbox();
            let mut replies = broker.client.subscribe(inbox.clone()).await?;
            broker.client.flush().await?;
            let (stop, mut stopping) = watch::channel(false);
            let serve_cfg = cfg.clone();
            let serve_client = broker.client.clone();
            let mut serve = tokio::task::spawn_local(async move {
                serve_probe_requests(&serve_cfg, &serve_client, sub, &mut stopping).await
            });

            // Hold the PubAcks until both control reports have arrived.
            for id in ["device/first", "device/second"] {
                let mut req = failed_probe();
                req.device_uid = Some(id.into());
                broker
                    .client
                    .publish_with_reply(
                        subject.clone(),
                        inbox.clone(),
                        serde_json::to_vec(&req)?.into(),
                    )
                    .await?;
            }
            for _ in 0..2 {
                let reply = replies.next().await.context("missing control reply")?;
                let report: CapabilitiesReport = serde_json::from_slice(&reply.payload)?;
                assert!(!report.supported);
                assert_eq!(report.error_code.as_deref(), Some("probe_failed"));
            }
            let first = scans.next().await.context("missing first scan")?;
            let second = scans.next().await.context("missing second scan")?;
            let one = addon_sdk::ocsf::decode(&first.payload)?;
            let two = addon_sdk::ocsf::decode(&second.payload)?;
            assert_ne!(one["id"], two["id"]);
            assert_ne!(one["device"]["uid"], two["device"]["uid"]);

            stop.send(true)?;
            assert!(
                timeout(Duration::from_millis(100), &mut serve)
                    .await
                    .is_err(),
                "responder exited while both scan acknowledgements were withheld"
            );

            broker
                .client
                .publish(
                    first.reply.context("missing first ack subject")?,
                    r#"{"stream":"events","seq":7}"#.into(),
                )
                .await?;
            broker.client.flush().await?;
            assert!(
                timeout(Duration::from_millis(100), &mut serve)
                    .await
                    .is_err(),
                "responder exited while second scan acknowledgement was still withheld"
            );

            broker
                .client
                .publish(
                    second.reply.context("missing second ack subject")?,
                    r#"{"stream":"events","seq":8}"#.into(),
                )
                .await?;
            broker.client.flush().await?;
            timeout(Duration::from_secs(2), &mut serve).await???;
            assert!(
                timeout(Duration::from_millis(100), scans.next())
                    .await
                    .is_err()
            );
            Ok(())
        }))
        .await?
}

#[tokio::test]
async fn daemon_shutdown_fails_when_probe_scan_drain_times_out() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let broker = Broker::start().await?;
        broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        let mut scans = broker.client.subscribe(OCSF_EVENT_SUBJECT).await?;
        broker.client.flush().await?;

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let shutdown_ctrl = shutdown_tx.clone();
        let cfg = DaemonConfig {
            workers: 1,
            shutdown_drain_timeout: Duration::from_millis(250),
            self_telemetry_interval: Duration::from_secs(60),
            ..config(&broker)
        };
        let subject = probe_subject(&cfg.pool_id);
        let daemon = std::thread::spawn(move || {
            CollectorDaemon::run_with_shutdown(cfg, shutdown_tx, shutdown_rx)
        });

        let payload: bytes::Bytes = serde_json::to_vec(&failed_probe())?.into();
        let reply = timeout(Duration::from_secs(5), async {
            loop {
                match broker
                    .client
                    .request(subject.clone(), payload.clone())
                    .await
                {
                    Ok(msg) => return Ok::<_, anyhow::Error>(msg),
                    Err(_) => sleep(Duration::from_millis(25)).await,
                }
            }
        })
        .await??;
        let report: CapabilitiesReport = serde_json::from_slice(&reply.payload)?;
        assert!(!report.supported);
        let _scan = scans.next().await.context("missing scan attempt")?;

        let _ = shutdown_ctrl.send(true);
        let result = tokio::task::spawn_blocking(move || daemon.join())
            .await?
            .expect("daemon thread panicked");
        let err = result.expect_err("interrupted probe drain must fail daemon shutdown");
        assert!(
            format!("{err:#}").contains("probe"),
            "unexpected shutdown error: {err:#}"
        );
        Ok(())
    })
    .await?
}

use super::*;
#[test]
fn records_are_protobuf_and_batched_separately_before_and_after_rules() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let mut broker = Broker::start();
        let js = broker.connect().await;
        let stream = js
            .create_stream(jetstream::stream::Config {
                name: "SYNTHETIC_LOGS".into(),
                subjects: vec!["logs.>".into()],
                ..Default::default()
            })
            .await
            .unwrap();
        let config = Config::from_string(&format!(
            r#"
[output]
nats_url = "{}"
nats_stream = "SYNTHETIC_LOGS"
nats_subject = "logs.normalized.syslog"
nats_timeout = 2000
nats_connect_attempts = 5
nats_connect_initial_backoff_ms = 10
nats_connect_max_backoff_ms = 20
nats_max_inflight = 1
nats_batch_max_records = 2
nats_batch_max_age_ms = 50
"#,
            broker.url
        ))
        .unwrap();
        let (tx, rx) = sync_channel(8);
        let worker = NATSWorker {
            cfg: NATSOutput::new(&config).cfg,
            arx: Arc::new(Mutex::new(rx)),
        };
        let publishing = tokio::spawn(worker.run());
        let stored = |expected: u64| {
            let mut stream = stream.clone();
            async move {
                timeout(Duration::from_secs(5), async {
                    while stream.info().await.unwrap().state.messages < expected {
                        sleep(Duration::from_millis(10)).await;
                    }
                })
                .await
                .unwrap_or_else(|_| panic!("fewer than {expected} messages were published"));
            }
        };

        // One window of one message keeps publication in arrival order.
        tx.send(record_frame("", "early")).unwrap();
        for body in ["a", "b", "c"] {
            tx.send(record_frame("sha256:one", body)).unwrap();
        }
        tx.send(record_frame("sha256:two", "d")).unwrap();
        // "d" has no successor: only its age publishes it while the queue is open.
        stored(4).await;
        tx.send(record_frame("sha256:two", "e")).unwrap();
        drop(tx);
        timeout(Duration::from_secs(5), publishing)
            .await
            .expect("publisher did not drain its open batch when the queue closed")
            .unwrap()
            .unwrap();

        let mut published = Vec::new();
        for sequence in 1..=stream.clone().info().await.unwrap().state.messages {
            let message = stream.get_raw_message(sequence).await.unwrap();
            let header = |name: &str| message.headers.get(name).map(|value| value.to_string());
            assert_eq!(
                header("Content-Type").as_deref(),
                Some("application/x-protobuf")
            );
            let rows = bodies(&Batch {
                payload: message.payload.to_vec(),
                ruleset: String::new(),
                records: 0,
            });
            published.push((
                message.subject.to_string(),
                rows.concat(),
                header("Sr-Log-Schema"),
                header("Sr-Ruleset-Id"),
            ));
        }
        let batch = |payload: &str, ruleset: &str| {
            (
                "logs.normalized.syslog".to_owned(),
                payload.to_owned(),
                Some("otlp-normalized-v1".to_owned()),
                Some(ruleset.to_owned()),
            )
        };
        assert_eq!(
            published,
            [
                (
                    "logs.normalized.syslog".to_owned(),
                    "early".to_owned(),
                    Some("otlp-normalized-v1".to_owned()),
                    None
                ),
                batch("ab", "sha256:one"),
                batch("c", "sha256:one"),
                batch("d", "sha256:two"),
                batch("e", "sha256:two"),
            ]
        );
    });
}

#[test]
fn failing_output_still_publishes_its_open_batch() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let mut broker = Broker::start();
        let js = broker.connect().await;
        let stream = js
            .create_stream(jetstream::stream::Config {
                name: "SYNTHETIC_LOGS".into(),
                subjects: vec!["logs.>".into()],
                ..Default::default()
            })
            .await
            .unwrap();
        let config = Config::from_string(&format!(
            r#"
[output]
nats_url = "{}"
nats_stream = "SYNTHETIC_LOGS"
nats_subject = "logs.normalized.syslog"
nats_timeout = 2000
nats_connect_attempts = 5
nats_connect_initial_backoff_ms = 10
nats_connect_max_backoff_ms = 20
nats_max_inflight_bytes = 128
nats_batch_max_age_ms = 600000
"#,
            broker.url
        ))
        .unwrap();
        let (tx, rx) = sync_channel(8);
        let worker = NATSWorker {
            cfg: NATSOutput::new(&config).cfg,
            arx: Arc::new(Mutex::new(rx)),
        };

        // Trigger a genuine fatal publish error (invalid ruleset header) on the
        // first batch while "a" sits in the open batch (different ruleset closes
        // the first batch and stages it, keeping "a" open). Keep `tx` alive so
        // only the fatal error—not queue closure—can flush "a".
        tx.send(record_frame("bad\nruleset", "trigger")).unwrap();
        tx.send(record_frame("sha256:one", "a")).unwrap();
        let error = timeout(Duration::from_secs(5), worker.run())
            .await
            .expect("a failing publisher must exit within its drain")
            .unwrap_err();
        assert!(error.contains("invalid input"), "{error}");
        drop(tx);

        let mut stream = stream.clone();
        assert_eq!(stream.info().await.unwrap().state.messages, 1);
        let message = stream.get_raw_message(1).await.unwrap();
        assert_eq!(message.subject.as_str(), "logs.normalized.syslog");
        assert_eq!(message.payload.as_ref(), &record_frame("", "a")[1..]);
    });
}

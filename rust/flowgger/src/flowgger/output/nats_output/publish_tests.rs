//! Check the transport separately from OTLP normalization and task setup.

use super::*;
use crate::allocations;
use std::hint::black_box;

fn batch() -> Batch {
    let record = record_frame("sha256:synthetic", "one synthetic syslog entry");
    let mut batcher = Batcher::new(Limits {
        records: 1,
        bytes: 4096,
        age: Duration::from_millis(100),
    });
    batcher
        .push(&record, tokio::time::Instant::now())
        .unwrap()
        .unwrap()
}

#[tokio::test]
async fn prepared_batches_publish_without_caller_allocations_and_retries_deduplicate() {
    let mut broker = Broker::start();
    let js = broker.connect().await;
    let (worker, _) = worker(&broker.url, 8, 4096);
    let publisher = NATSPublisher { cfg: worker.cfg };
    let shared = AsyncMutex::new(Arc::new(publisher.connect_with_retry().await.unwrap()));
    let mut ids = IngressIdGenerator::new();
    let messages = (0..65)
        .map(|_| Message::new(batch(), &mut ids))
        .collect::<Vec<_>>();
    publisher
        .publish_with_retry(&shared, &messages[0])
        .await
        .unwrap();

    let before = allocations::count();
    black_box(vec![0u8; 32]);
    assert!(allocations::count() > before);

    let before = allocations::count();
    for message in &messages[1..] {
        publisher
            .publish_with_retry(&shared, message)
            .await
            .unwrap();
    }
    assert_eq!(
        allocations::count(),
        before,
        "steady-state publish allocated"
    );
    publisher
        .publish_with_retry(&shared, &messages[1])
        .await
        .unwrap();
    let mut stream = js.get_stream("SYNTHETIC_LOGS").await.unwrap();
    assert_eq!(stream.info().await.unwrap().state.messages, 65);
    let stored = stream.get_raw_message(2).await.unwrap();
    assert_eq!(stored.payload, messages[1].payload);
    assert_eq!(
        stored.headers.get("Nats-Msg-Id").unwrap().as_str(),
        messages[1].id()
    );
}

#[tokio::test]
async fn unexpected_ack_domain_is_an_attempted_publish() {
    let mut broker = Broker::start();
    let js = broker.connect().await;
    let (worker, _) = worker(&broker.url, 2, 4096);
    let mut publisher = NATSPublisher { cfg: worker.cfg };
    let conn = publisher.connect_with_retry().await.unwrap();
    // The stream has already been provisioned. Require a different domain on
    // the data connection so that the broker stores the record but its ACK fails.
    publisher.cfg.domain = Some("other".to_string());
    let message = Message::new(batch(), &mut IngressIdGenerator::new());
    let failure = message
        .publish(&conn.push, &publisher.cfg)
        .await
        .unwrap_err();
    assert!(matches!(failure.error.kind, PushErrorKind::UnexpectedAck));
    assert!(failure.possible_store_started.is_some());
    let mut stream = js.get_stream("SYNTHETIC_LOGS").await.unwrap();
    assert_eq!(stream.info().await.unwrap().state.messages, 1);
}

#[hegel::test]
fn props_ingress_ids_are_distinct_and_batch_payloads_move_without_copying(tc: hegel::TestCase) {
    use hegel::generators as gs;
    let seed = tc.draw(gs::integers::<u64>());
    let count = tc.draw(gs::integers::<usize>().min_value(1).max_value(64));
    let mut ids = IngressIdGenerator::from_seed(seed.to_be_bytes());
    for index in 0..count {
        let payload = vec![index as u8; 24];
        let address = payload.as_ptr();
        let message = Message::new(
            Batch {
                payload,
                ruleset: String::new(),
                records: 1,
            },
            &mut ids,
        );
        assert_eq!(message.payload.as_ptr(), address);
        assert_eq!(message.id(), format!("flowgger-{seed:016x}{index:016x}"));
    }
}

#[test]
#[ignore = "measured in //rust/flowgger:flowgger_normalized_bench"]
fn bench_normalized_path_publish_preparation() {
    let mut ids = IngressIdGenerator::new();
    let mut criterion = normalized::tests::criterion();
    criterion.bench_function("syslog/prepare_publish", |bench| {
        bench.iter_batched(
            batch,
            |input| black_box(Message::new(input, &mut ids)),
            criterion::BatchSize::SmallInput,
        );
    });
}

async fn reject_config(url: &str, expected: &str, mutate: impl FnOnce(&mut NATSConfig)) {
    let (mut worker, records) = worker(url, 2, 4096);
    drop(records);
    mutate(&mut worker.cfg);
    worker.cfg.connect_attempts = 0;
    worker.cfg.connect_initial_backoff = Duration::from_millis(250);
    worker.cfg.connect_max_backoff = Duration::from_millis(250);
    let err = timeout(Duration::from_secs(3), worker.run())
        .await
        .expect("invalid publisher setting entered unlimited retry loop")
        .expect_err("invalid publisher setting must fail startup");
    assert!(
        err.contains(expected),
        "expected error containing {expected:?}, got: {err}"
    );
}

#[tokio::test]
async fn invalid_publisher_settings_fail_before_stream_setup_with_unlimited_retries() {
    const AUTH_ONLY: &str = r#"
authorization {
  users = [
    { user: owner, password: synthetic }
  ]
}
"#;
    let mut auth_broker = Broker::start_with_store::<&str>(5_000_000_000, AUTH_ONLY, &[]);
    let auth_js = auth_broker
        .connect_with(|| ConnectOptions::with_user_and_password("owner".into(), "synthetic".into()))
        .await;
    let rejected_url = auth_broker.url.replacen("://", "://synthetic:wrong@", 1);
    reject_config(&rejected_url, "userinfo", |_| {}).await;
    assert_eq!(auth_js.query_account().await.unwrap().streams, 0);

    let mut broker = Broker::start();
    let js = broker.connect().await;
    let url = &broker.url;
    let over_limit = "S".repeat(jetstream_push::slots::MAX_META_LEN + 1);
    let bad_creds = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(bad_creds.path(), "not-a-nats-creds-file").unwrap();
    reject_config(url, "1..=128", |cfg| cfg.stream = over_limit.clone()).await;
    reject_config(url, "printable ASCII", |cfg| {
        cfg.stream = "bad stream".into()
    })
    .await;
    for bad in [
        "bad.stream",
        "bad*stream",
        "bad>stream",
        "bad/stream",
        "bad\\stream",
    ] {
        reject_config(url, "must not contain", |cfg| cfg.stream = bad.into()).await;
    }
    reject_config(url, "1..=128", |cfg| cfg.domain = Some(String::new())).await;
    reject_config(url, "1..=128", |cfg| cfg.domain = Some(over_limit)).await;
    reject_config(url, "printable ASCII", |cfg| {
        cfg.domain = Some("bad domain".into())
    })
    .await;
    for bad in [
        "bad.domain",
        "bad*domain",
        "bad>domain",
        "bad/domain",
        "bad\\domain",
    ] {
        reject_config(url, "must not contain", |cfg| {
            cfg.domain = Some(bad.into())
        })
        .await;
    }
    for suffix in ["/path", "?foo=bar", "#frag"] {
        reject_config(url, "path, query, or fragment", |cfg| {
            cfg.url = format!("{url}{suffix}")
        })
        .await;
    }
    reject_config(url, "invalid NATS endpoint", |cfg| {
        cfg.url = url.replacen("nats://", "http://", 1)
    })
    .await;
    reject_config(url, "no CA certificate", |cfg| {
        cfg.url = cfg.url.replacen("nats://", "tls://", 1)
    })
    .await;
    reject_config(url, "managed NATS TLS requires a CA file", |cfg| {
        cfg.cert_policy_file = Some(PathBuf::from("/synthetic/absent/nats-policy.json"));
    })
    .await;
    reject_config(url, "absolute without parent traversal", |cfg| {
        let placeholder = Some(PathBuf::from("/synthetic/absent/file.pem"));
        cfg.tls_ca = placeholder.clone();
        cfg.tls_cert = placeholder.clone();
        cfg.tls_key = placeholder;
        cfg.cert_policy_file = Some(PathBuf::from("relative/nats-policy.json"));
    })
    .await;
    reject_config(url, "NATS USER JWT", |cfg| {
        cfg.creds_file = Some(bad_creds.path().into())
    })
    .await;
    reject_config(url, "nats_timeout", |cfg| cfg.timeout = Duration::ZERO).await;
    reject_config(url, "port", |cfg| cfg.url = "nats://127.0.0.1:0".into()).await;
    reject_config(url, "certificate and private key", |cfg| {
        cfg.tls_cert = Some("/synthetic/absent/cert.pem".into())
    })
    .await;
    reject_config(url, "certificate and private key", |cfg| {
        cfg.tls_key = Some("/synthetic/absent/key.pem".into())
    })
    .await;
    assert_eq!(js.query_account().await.unwrap().streams, 0);
}

#[tokio::test]
async fn pre_enqueue_invalid_input_fails_without_retrying() {
    let mut broker = Broker::start();
    let _js = broker.connect().await;
    let (mut worker, _) = worker(&broker.url, 2, 4096);
    worker.cfg.connect_attempts = 0;
    let publisher = NATSPublisher { cfg: worker.cfg };
    let shared = AsyncMutex::new(Arc::new(publisher.connect_with_retry().await.unwrap()));
    let message = Message::new(
        Batch {
            payload: vec![1, 2, 3],
            ruleset: "bad\nruleset".into(),
            records: 1,
        },
        &mut IngressIdGenerator::new(),
    );
    let err = timeout(
        Duration::from_secs(3),
        publisher.publish_with_retry(&shared, &message),
    )
    .await
    .expect("pre-enqueue InvalidInput must not retry indefinitely")
    .expect_err("invalid header value must fail publish");
    assert!(err.contains("invalid input"), "unexpected error: {err}");
}

#[test]
fn a_single_record_batch_does_not_reserve_space_for_more_records() {
    let single = batch();
    assert_eq!(single.payload.capacity(), single.payload.len());
}

#[test]
fn full_and_partially_filled_batches_share_one_owner_without_copying() {
    let mut ids = IngressIdGenerator::new();
    for spare in [0, 64] {
        let mut batch = batch();
        batch.payload.reserve_exact(spare);
        let data = batch.payload.as_ptr();
        let before = allocations::count();
        let message = Message::new(batch, &mut ids);
        let owned = allocations::count();
        assert!(owned - before <= 1, "more than one owner allocation");
        let retry = message.payload.clone();
        assert_eq!(allocations::count(), owned);
        assert_eq!(retry.as_ptr(), data);
        assert_eq!(message.payload.as_ptr(), data);
    }
}

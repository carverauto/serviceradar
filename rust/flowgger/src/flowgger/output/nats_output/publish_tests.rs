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

#[tokio::test]
async fn invalid_publisher_settings_fail_before_stream_setup_with_unlimited_retries() {
    let mut broker = Broker::start();
    let js = broker.connect().await;
    let url = broker.url.replacen("://", "://synthetic@", 1);
    let (mut worker, records) = worker(&url, 2, 4096);
    drop(records);
    worker.cfg.connect_attempts = 0;
    worker.cfg.connect_initial_backoff = Duration::from_millis(250);
    worker.cfg.connect_max_backoff = Duration::from_millis(250);
    let err = timeout(Duration::from_secs(3), worker.run())
        .await
        .expect("invalid endpoint should not enter reconnect loop")
        .expect_err("publisher must reject inline auth");
    assert!(err.contains("userinfo"), "unexpected error: {err}");
    assert_eq!(js.query_account().await.unwrap().streams, 0);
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

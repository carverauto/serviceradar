//! A leaf whose store the output's stream has filled, or could fill.

use super::*;
use async_nats::jetstream::stream::Config as StreamConfig;

const STORE: u64 = 20_000_000;
const FLOWS: &str = "SYNTHETIC_FLOWS";

/// Starts a broker with a 20 MB store in which a stream without a size limit,
/// as the output used to create it, has left no room for another stream. Then
/// starts the output with `max_bytes` for its stream and waits until it is up.
/// Returns the stream's limit and whether the other stream accepts a message.
async fn start_output_on_full_store(max_bytes: i64) -> (i64, bool) {
    let mut broker = Broker::start_with_store::<&str>(STORE, "", &[]);
    let js = broker.connect().await;
    for (name, subject, max_bytes) in [
        (FLOWS, "flows.>", 5_000_000),
        ("SYNTHETIC_LOGS", "logs.normalized.synthetic", -1),
    ] {
        js.create_stream(StreamConfig {
            name: name.into(),
            subjects: vec![subject.into()],
            max_bytes,
            ..Default::default()
        })
        .await
        .unwrap();
    }
    let publish = |subject: &'static str| {
        let js = js.clone();
        async move {
            let sent = js.publish(subject, vec![b'x'; 100_000].into()).await;
            sent.unwrap().await.is_ok()
        }
    };
    let mut accepted = 0;
    while publish("logs.normalized.synthetic").await {
        accepted += 1;
        assert!(
            accepted < 1_000,
            "the broker does not enforce its store size"
        );
    }
    assert!(
        !publish("flows.raw").await,
        "a full store blocks every stream"
    );

    let (mut worker, records) = worker_with(&broker.url, 1, 1024, 5_000, "");
    worker.cfg.stream_max_bytes = Some(max_bytes);
    // With its queue closed, the output stops once it has started.
    drop(records);
    timeout(Duration::from_secs(30), worker.run())
        .await
        .expect("the output neither started nor failed")
        .expect("a size limit never keeps the output from starting");

    let limit = js
        .get_stream("SYNTHETIC_LOGS")
        .await
        .unwrap()
        .cached_info()
        .config
        .max_bytes;
    (limit, publish("flows.raw").await)
}

#[test]
fn the_output_frees_a_store_that_its_unlimited_stream_filled() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        assert_eq!(
            start_output_on_full_store(4_000_000).await,
            (4_000_000, true)
        );
        // More than the store can reserve: refused, and nothing gets worse.
        assert_eq!(start_output_on_full_store(19_000_000).await, (-1, false));
    });
}

#[tokio::test]
async fn refused_stream_create_fails_startup_even_with_unlimited_connect_attempts() {
    let mut broker = Broker::start_with_store::<&str>(1_000_000, "", &[]);
    let _js = broker.connect().await;
    let (mut worker, records) = worker_with(&broker.url, 1, 1024, 2_000, "");
    worker.cfg.connect_attempts = 0;
    worker.cfg.connect_initial_backoff = Duration::from_secs(1);
    worker.cfg.connect_max_backoff = Duration::from_secs(1);
    worker.cfg.stream_max_bytes = Some(4_000_000);
    drop(records);
    let err = timeout(Duration::from_secs(5), worker.run())
        .await
        .expect("refused stream create must not retry forever")
        .expect_err("refused stream create must fail startup");
    assert!(
        err.contains("could not be created"),
        "expected stream creation refusal, got: {err}"
    );
}

#[tokio::test]
async fn joining_an_owned_stream_preserves_its_limits_and_replica_count() {
    let mut broker = Broker::start();
    let js = broker.connect().await;
    let mut stream = js
        .create_stream(StreamConfig {
            name: "SYNTHETIC_LOGS".into(),
            subjects: vec!["synthetic.owner".into()],
            max_bytes: 65_536,
            num_replicas: 1,
            metadata: [("serviceradar.owner".into(), "otel-log-collector".into())].into(),
            ..Default::default()
        })
        .await
        .unwrap();
    let (mut worker, _) = worker_with(&broker.url, 1, 1024, 2_000, "nats_stream_replicas = 3");
    worker.cfg.stream_max_bytes = Some(4096);
    NATSPublisher { cfg: worker.cfg }
        .connect_once()
        .await
        .unwrap();
    let stored = &stream.info().await.unwrap().config;
    assert_eq!(stored.metadata["serviceradar.owner"], "otel-log-collector");
    assert_eq!(stored.max_bytes, 65_536);
    assert_eq!(stored.num_replicas, 1);
    assert!(stored.subjects.iter().any(|s| s == "synthetic.owner"));
    assert!(
        stored
            .subjects
            .iter()
            .any(|s| s == "logs.normalized.synthetic")
    );
}

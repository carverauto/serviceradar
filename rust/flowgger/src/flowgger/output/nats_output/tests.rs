use super::*;
use std::sync::mpsc::sync_channel;

fn output_with(setting: &str) -> NATSOutput {
    let cfg = Config::from_string(&format!(
        "[output]\nnats_url = \"nats://localhost:4222\"\n{setting}\n"
    ))
    .unwrap();
    NATSOutput::new(&cfg)
}

#[test]
#[should_panic(expected = "output.nats_timeout must be a positive integer")]
fn rejects_zero_publish_timeout() {
    output_with("nats_timeout = 0");
}

#[test]
#[should_panic(expected = "output.nats_timeout must be a positive integer")]
fn rejects_negative_publish_timeout_before_conversion() {
    output_with("nats_timeout = -1");
}

#[test]
#[should_panic(expected = "output.nats_threads")]
fn rejects_zero_workers_instead_of_starting_without_a_publisher() {
    output_with("nats_threads = 0");
}

#[test]
#[should_panic(expected = "output.nats_threads")]
fn rejects_negative_worker_count() {
    output_with("nats_threads = -1");
}

#[test]
#[should_panic(expected = "output.nats_threads")]
fn rejects_worker_count_that_would_wrap_to_zero() {
    output_with("nats_threads = 4294967296");
}

#[test]
#[should_panic(expected = "output.nats_connect_attempts")]
fn rejects_retry_count_that_would_wrap_to_unlimited() {
    output_with("nats_connect_attempts = 4294967296");
}

#[test]
#[should_panic(expected = "output.nats_stream_replicas")]
fn rejects_negative_replica_count() {
    output_with("nats_stream_replicas = -1");
}

#[test]
#[should_panic(expected = "output.nats_connect_initial_backoff_ms")]
fn rejects_negative_initial_backoff() {
    output_with("nats_connect_initial_backoff_ms = -1");
}

#[test]
#[should_panic(expected = "output.nats_connect_max_backoff_ms")]
fn rejects_negative_max_backoff() {
    output_with("nats_connect_max_backoff_ms = -1");
}

#[test]
fn zero_attempts_keeps_unlimited_retries_with_a_nonzero_delay() {
    let cfg = output_with("nats_connect_attempts = 0\nnats_connect_initial_backoff_ms = 0\nnats_connect_max_backoff_ms = 0").cfg;
    assert_eq!(cfg.connect_attempts, 0);
    assert_eq!(cfg.connect_initial_backoff, Duration::from_millis(1));
    assert_eq!(cfg.connect_max_backoff, cfg.connect_initial_backoff);
}

#[hegel::test]
fn props_publisher_settings_keep_their_units_and_range(tc: hegel::TestCase) {
    use hegel::generators::integers;
    let timeout = tc.draw(integers::<u32>().min_value(1));
    let workers = tc.draw(integers::<u32>().min_value(1).max_value(32));
    let attempts = tc.draw(integers::<u32>());
    let output = output_with(&format!(
        "nats_threads = {workers}\nnats_connect_attempts = {attempts}\nnats_timeout = {timeout}"
    ));
    assert_eq!(output.workers, workers);
    assert_eq!(output.cfg.connect_attempts, attempts);
    assert_eq!(output.cfg.timeout, Duration::from_millis(timeout.into()));
}

#[test]
fn enrolled_domain_is_retained_in_output_configuration() {
    let config = Config::from_string(
        r#"
[output]
nats_url = "nats://localhost:4222"
nats_domain = "synthetic_edge"
"#,
    )
    .unwrap();
    assert_eq!(
        NATSOutput::new(&config).cfg.domain.as_deref(),
        Some("synthetic_edge")
    );
}

#[test]
fn idle_queue_does_not_block_current_thread_runtime() {
    let runtime = RtBuilder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let (tx, rx) = sync_channel(1);
    let arx = Arc::new(Mutex::new(rx));

    runtime.block_on(async move {
        let mut records = receive_records(arx).unwrap();
        let receive_task = tokio::spawn(async move { records.recv().await });

        timeout(Duration::from_secs(1), sleep(Duration::from_millis(10)))
            .await
            .expect("the current-thread runtime must remain live while the queue is idle");
        assert!(!receive_task.is_finished());

        drop(tx);
        assert_eq!(receive_task.await.unwrap(), None);
    });
}

#[test]
fn retry_backoff_is_capped() {
    let maximum = Duration::from_secs(30);
    assert_eq!(next_backoff(Duration::from_secs(16), maximum), maximum);
    assert_eq!(next_backoff(maximum, maximum), maximum);
}

#[test]
fn acknowledgment_retry_horizon_reserves_a_publish_timeout() {
    assert_eq!(
        ack_retry_horizon(Duration::from_secs(120), Duration::from_secs(30)),
        Some(Duration::from_secs(90))
    );
    assert_eq!(
        ack_retry_horizon(Duration::from_secs(600), Duration::from_secs(30)),
        Some(Duration::from_secs(90))
    );
    assert_eq!(
        ack_retry_horizon(Duration::from_secs(60), Duration::from_secs(30)),
        Some(Duration::from_secs(30))
    );
    assert_eq!(
        ack_retry_horizon(Duration::from_secs(30), Duration::from_secs(30)),
        None
    );
    assert_eq!(
        ack_retry_horizon(Duration::ZERO, Duration::from_secs(30)),
        None
    );
}

#[test]
fn retry_budget_expires_and_rejects_backoff_that_consumes_it() {
    let started = Instant::now();
    let deadline =
        ack_retry_deadline(started, Duration::from_secs(120), Duration::from_secs(30)).unwrap();

    assert_eq!(
        remaining_retry_budget(deadline, started + Duration::from_secs(30)),
        Some(Duration::from_secs(60))
    );
    assert_eq!(
        retry_delay(Duration::from_secs(10), Duration::from_secs(60)),
        Some(Duration::from_secs(10))
    );
    assert_eq!(
        retry_delay(Duration::from_secs(60), Duration::from_secs(60)),
        None
    );
    assert_eq!(remaining_retry_budget(deadline, deadline), None);
    assert_eq!(
        remaining_retry_budget(deadline, deadline + Duration::from_millis(1)),
        None
    );
}

#[test]
fn only_per_record_publish_errors_are_permanent() {
    let broker = |err_code| PushErrorKind::BrokerError {
        code: 400,
        err_code,
        description: String::new(),
    };
    for kind in [PushErrorKind::PayloadTooLarge, broker(10070), broker(10071)] {
        assert!(permanent_publish_error(&kind));
    }
    for kind in [
        PushErrorKind::NoResponders,
        PushErrorKind::Timeout,
        PushErrorKind::Disconnected,
        PushErrorKind::UnexpectedAck,
        broker(10059),
        broker(10060),
    ] {
        assert!(!permanent_publish_error(&kind));
    }
}

#[test]
fn generated_message_id_is_stable_header_safe_hex() {
    let mut ids = IngressIdGenerator::new();
    let message = Message::new(
        Batch {
            payload: vec![1],
            ruleset: String::new(),
            records: 1,
        },
        &mut ids,
    );
    let suffix = message
        .id()
        .strip_prefix("flowgger-")
        .expect("message ID prefix");
    assert_eq!(suffix.len(), 32);
    assert!(suffix.bytes().all(|byte| byte.is_ascii_hexdigit()));
}

#[test]
#[should_panic(expected = "logs.normalized.syslog")]
fn rejects_an_untrusted_log_subject() {
    let config = Config::from_string(
        r#"
[output]
nats_url = "nats://localhost:4222"
nats_subject = "logs.syslog"
"#,
    )
    .unwrap();
    NATSOutput::new(&config);
}

#[test]
#[should_panic(expected = "output.nats_subject must be logs.normalized.syslog")]
fn rejects_a_different_normalized_source() {
    let config = Config::from_string(
        r#"
[output]
nats_url = "nats://localhost:4222"
nats_subject = "logs.normalized.trap"
"#,
    )
    .unwrap();
    NATSOutput::new(&config);
}

#[tokio::test]
async fn buffered_records_do_not_wait_for_thread_handoffs() {
    let (tx, rx) = sync_channel(32);
    for n in 0..32 {
        tx.send(vec![n]).unwrap();
    }
    let mut input = receive_records(Arc::new(Mutex::new(rx))).unwrap();
    for n in 0..32 {
        tokio::select! {
            biased;
            item = input.recv() => assert_eq!(item, Some(Ok(vec![n]))),
            _ = std::future::ready(()) => panic!("buffered record {n} was not ready"),
        }
    }
    drop(tx);
    assert_eq!(input.recv().await, None);
}

#[tokio::test]
async fn cancelled_idle_read_keeps_the_next_record_in_order() {
    let (tx, rx) = sync_channel(2);
    let mut input = receive_records(Arc::new(Mutex::new(rx))).unwrap();
    // An ACK or the batch age timer can win the select after a read started.
    for _ in 0..3 {
        tokio::select! {
            biased;
            item = input.recv() => panic!("idle input returned {item:?}"),
            _ = std::future::ready(()) => {}
        }
    }
    tx.send(vec![1]).unwrap();
    tx.send(vec![2]).unwrap();
    drop(tx);
    timeout(Duration::from_secs(2), async {
        assert_eq!(input.recv().await, Some(Ok(vec![1])));
        assert_eq!(input.recv().await, Some(Ok(vec![2])));
        assert_eq!(input.recv().await, None);
    })
    .await
    .expect("input did not drain");
}

#[tokio::test]
async fn workers_sharing_a_small_queue_drain_every_record_once() {
    let (tx, rx) = sync_channel(2);
    let queue = Arc::new(Mutex::new(rx));
    let mut workers = tokio::task::JoinSet::new();
    for _ in 0..3 {
        let mut input = receive_records(Arc::clone(&queue)).unwrap();
        workers.spawn(async move {
            let mut ids = Vec::new();
            while let Some(item) = input.recv().await {
                ids.push(u16::from_be_bytes(item.unwrap().try_into().unwrap()));
            }
            ids
        });
    }
    drop(queue);
    let sender = thread::spawn(move || {
        for id in 0..1024u16 {
            tx.send(id.to_be_bytes().to_vec()).unwrap();
        }
    });
    let mut ids = Vec::new();
    timeout(Duration::from_secs(5), async {
        while let Some(result) = workers.join_next().await {
            ids.extend(result.unwrap());
        }
    })
    .await
    .expect("shared input failed to drain when the sender closed");
    sender.join().unwrap();
    ids.sort_unstable();
    assert_eq!(ids, (0..1024u16).collect::<Vec<_>>());
}

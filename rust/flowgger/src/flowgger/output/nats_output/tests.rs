use super::*;
use std::sync::mpsc::sync_channel;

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

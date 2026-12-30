use futures::FutureExt;

use super::*;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn queued_idle_heartbeat_past_hb_deadline_keeps_pull_alive() {
    let Some(nats) = start_nats().await else {
        return;
    };

    create_stream_and_durable(
        &nats.js,
        "HBDRAIN",
        "hbdrain.>",
        "writer-hbdrain",
        Duration::from_secs(30),
    )
    .await;

    let cfg = PullConfig {
        max_messages: 10,
        max_bytes: 1024 * 1024,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_millis(250),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(nats.js.clone(), "HBDRAIN", "writer-hbdrain", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    session.pull(10, 1024 * 1024).await.unwrap().unwrap();
    let initial_last_activity = session.capacity().active_pull().unwrap().last_activity;

    // Sleep past heartbeat_timeout (2 * 250ms + 250ms = 750ms) without polling
    // so real idle heartbeats accumulate in the subscriber channel.
    tokio::time::sleep(Duration::from_millis(1000)).await;

    // Simulate poll_bindings' non-blocking poll.
    let polled = session.next_with_external_timer().now_or_never();
    assert!(
        polled.is_none(),
        "expected Pending with pull still active, got settlement {:?}",
        session.last_settlement()
    );
    assert!(
        session.capacity().has_active_pull(),
        "pull was falsely settled: {:?}",
        session.last_settlement()
    );
    let refreshed = session.capacity().active_pull().unwrap().last_activity;
    assert!(
        refreshed > initial_last_activity,
        "expected queued idle heartbeat to refresh last_activity"
    );
    assert!(session.last_settlement().is_none());

    // Subsequent message must still arrive on the same live pull.
    nats.js
        .publish("hbdrain.a", "after-hb".into())
        .await
        .unwrap()
        .await
        .unwrap();
    let msg = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("expected message on the kept-alive pull");
    assert_eq!(msg.message.payload.as_ref(), b"after-hb");
    assert!(session.last_settlement().is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn queued_ok_message_past_deadline_is_delivered_immediately() {
    let Some(nats) = start_nats().await else {
        return;
    };

    create_stream_and_durable(
        &nats.js,
        "OKDRAIN",
        "okdrain.>",
        "writer-okdrain",
        Duration::from_secs(30),
    )
    .await;

    let cfg = PullConfig {
        max_messages: 10,
        max_bytes: 1024 * 1024,
        expires: Duration::from_millis(500),
        idle_heartbeat: Duration::ZERO,
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(nats.js.clone(), "OKDRAIN", "writer-okdrain", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    session.pull(10, 1024 * 1024).await.unwrap().unwrap();
    let deadline = session.capacity().active_pull().unwrap().deadline;

    nats.js
        .publish("okdrain.a", "queued-ok".into())
        .await
        .unwrap()
        .await
        .unwrap();

    // Give NATS a moment to deliver, then wait strictly past the client deadline.
    let wait = deadline
        .saturating_duration_since(Instant::now())
        .saturating_add(Duration::from_millis(150));
    tokio::time::sleep(wait).await;

    // Non-blocking poll must deliver the queued OK message rather than settling Expired.
    let polled = session.next_with_external_timer().now_or_never();
    let msg = match polled {
        Some(Ok(Some(msg))) => msg,
        other => panic!(
            "expected queued OK message past deadline, got {} (last_settlement={:?})",
            match other {
                None => "Pending",
                Some(Ok(None)) => "Ok(None)",
                Some(Err(_)) => "Err",
                Some(Ok(Some(_))) => unreachable!(),
            },
            session.last_settlement()
        ),
    };
    assert_eq!(msg.message.payload.as_ref(), b"queued-ok");
    assert!(
        session.last_settlement().is_none(),
        "expected no local Expired settlement before queued message, got {:?}",
        session.last_settlement()
    );
}

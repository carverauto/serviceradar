use super::*;

#[tokio::test]
async fn only_first_message_refusal_sets_the_oversize_floor() {
    let Some(nats) = start_nats().await else { return };
    create_stream_and_durable(&nats.js, "SIZE", "size.>", "writer-size", Duration::from_secs(30)).await;
    for len in [6000, 3000] {
        nats.js.publish("size.a", vec![0; len].into()).await.unwrap().await.unwrap();
    }
    let binder = BindOnlyConsumer::new(nats.js.clone(), "SIZE", "writer-size", PullConfig::default()).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();
    session.pull(2, 8192).await.unwrap().unwrap();
    assert_eq!(session.next_message().await.unwrap().unwrap().message.payload.len(), 6000);
    assert!(session.next_message().await.unwrap().is_none());
    assert_eq!(session.last_settlement().unwrap().reason, PullSettlementReason::ByteBudgetExhausted);
    assert_eq!(session.capacity().oversize_floor(), None);
    session.pull(1, 2048).await.unwrap().unwrap();
    assert!(session.next_message().await.unwrap().is_none());
    assert_eq!(session.capacity().oversize_floor(), Some(2048));
    session.pull(1, 8192).await.unwrap().unwrap();
    assert_eq!(session.next_message().await.unwrap().unwrap().message.payload.len(), 3000);
}

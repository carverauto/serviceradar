#[path = "../../src/test_nats.rs"]
mod test_nats;

use std::sync::Arc;
use std::time::Instant;

use async_nats::jetstream::{consumer, stream};
use jetstream_pull::{AckBatcher, AckHandle, BindOnlyConsumer, InFlightTracker, QueuedAck};
use serviceradar_telemetry_writer::{coalescer::MessageBatchTracker, sealed};

#[tokio::test]
async fn explicit_delivery_to_ack_reuses_binding_identity_after_warmup() {
    let nats = test_nats::start_nats().await;
    let stream = nats.js.create_stream(stream::Config {
        name: "EXAMPLE".into(),
        subjects: vec!["example.logs".into()],
        ..Default::default()
    }).await.unwrap();
    let mut durable = stream.create_consumer(consumer::pull::Config {
        durable_name: Some("logs-b127".into()),
        ack_policy: consumer::AckPolicy::Explicit,
        ..Default::default()
    }).await.unwrap();
    let mut names = None;
    let mut session = BindOnlyConsumer::new(
        nats.js.clone(), "EXAMPLE", "logs-b127", Default::default(),
    ).unwrap().into_session_with_retry(true).await.unwrap();
    let mut tracker = MessageBatchTracker::new();
    let mut flight = InFlightTracker::new();
    for seq in 1..=16 {
        nats.js.publish("example.logs", "example".into()).await.unwrap().await.unwrap();
        session.pull(1, 1 << 20).await.unwrap().unwrap();
        let delivery = session.next_message().await.unwrap().unwrap();
        let (stream_name, consumer_name) = names.get_or_insert_with(|| {
            (delivery.handle.stream.clone(), delivery.handle.consumer.clone())
        });
        assert!(Arc::ptr_eq(stream_name, &delivery.handle.stream));
        assert!(Arc::ptr_eq(consumer_name, &delivery.handle.consumer));
        let message = async_nats::jetstream::Message {
            message: delivery.message,
            context: nats.js.clone(),
        };
        let mut prepare = || {
            let (handle, pending) = AckHandle::from_message(
                &message, consumer::AckPolicy::Explicit, stream_name, consumer_name,
            ).unwrap();
            assert_eq!(pending, 0);
            flight.insert(&handle, Instant::now());
            let id = tracker.register(handle);
            tracker.add_table_loads(id, 1);
            tracker.seal(id);
            assert!(tracker.pop_ack_ready().is_none());
            tracker.complete_table_load(id);
            let handle = tracker.pop_ack_ready().unwrap();
            let frame = handle.planned_ack();
            assert_eq!(frame.reply, delivery.handle.reply);
            assert_eq!(frame.stream_sequence, seq);
            assert_eq!(frame.kind, QueuedAck::Ack);
            handle
        };
        let handle = if seq == 1 { prepare() } else { sealed(prepare) };
        AckBatcher::flush_explicit(&nats.client, std::slice::from_ref(&handle)).await.unwrap();
        sealed(|| {
            assert!(flight.remove(handle.consumer_sequence).is_some());
            session.mark_settled(&handle);
        });
    }
    tokio::time::timeout(std::time::Duration::from_secs(2), async {
        while durable.info().await.unwrap().ack_floor.stream_sequence != 16 {
            tokio::task::yield_now().await;
        }
    }).await.unwrap();
}

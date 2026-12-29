// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

use super::*;
use crate::tables::DatasetId;
use crate::worker::routing::BINDINGS;

#[test]
fn lease_manager_partitions_blocks() {
    let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
    cfg.worker_count = 2;
    cfg.ordered_block_ids = vec![0, 1, 2, 3];
    let w0 = LeaseManager::new(0, &cfg);
    let w1 = LeaseManager::new(1, &cfg);
    assert_eq!(w0.assigned_blocks(), &[0, 2]);
    assert_eq!(w1.assigned_blocks(), &[1, 3]);
}

#[tokio::test]
async fn stale_acquisition_and_renewal_exclude_the_block() {
    let nats = crate::test_nats::start_nats().await;
    let mut cfg = WriterConfig::default_with_nats(&nats.url);
    cfg.worker_count = 1;
    cfg.ordered_block_ids = vec![0, 1];
    nats.js
        .create_key_value(async_nats::jetstream::kv::Config {
            bucket: cfg.lease_bucket.clone(),
            ..Default::default()
        })
        .await
        .unwrap();
    let metrics = WorkerMetrics::default();
    let mut manager = LeaseManager::new(0, &cfg);
    manager.fencing.check_and_advance(0, u64::MAX).unwrap();
    assert!(!manager.ensure_assigned(&nats.js, &metrics, &mut []).await);
    assert!(
        manager
            .client
            .as_ref()
            .unwrap()
            .current(0)
            .await
            .unwrap()
            .is_some()
    );
    assert!(!manager.holds_block(0));
    assert!(manager.holds_block(1));
    let revision = manager.held[&1].revision;
    manager.last_renew = Instant::now() - manager.renew_interval;
    manager.renew_due(&mut [], &metrics).await;
    assert!(manager.held[&1].revision > revision);
    manager.fencing.check_and_advance(1, u64::MAX).unwrap();
    manager.last_renew = Instant::now() - manager.renew_interval;
    manager.renew_due(&mut [], &metrics).await;
    assert!(!manager.holds_block(1));
}

#[tokio::test]
async fn revoke_blocks_removes_lease_and_clears_only_matching_ordered_bindings() {
    let logs = *BINDINGS
        .iter()
        .find(|b| b.dataset == DatasetId::Logs)
        .expect("LOGS binding");
    let b0 = BindingState::new(
        logs,
        "serviceradar-event-writer-logs-b000".to_owned(),
        Some(0),
    );
    let b2 = BindingState::new(
        logs,
        "serviceradar-event-writer-logs-b002".to_owned(),
        Some(2),
    );
    let mut bindings = vec![b0, b2];
    let nats = crate::test_nats::start_nats().await;
    let stream = nats
        .js
        .create_stream(async_nats::jetstream::stream::Config {
            name: logs.stream.to_owned(),
            subjects: vec!["logs.>".to_owned()],
            ..Default::default()
        })
        .await
        .unwrap();
    for state in &mut bindings {
        let block = state.lease_block_id.unwrap();
        stream
            .create_consumer(async_nats::jetstream::consumer::pull::Config {
                durable_name: Some(state.durable.clone()),
                filter_subject: format!("logs.v1.b{block:03}.>"),
                ack_wait: Duration::from_millis(400),
                ..Default::default()
            })
            .await
            .unwrap();
        let config = jetstream_pull::PullConfig {
            in_progress_interval: Duration::from_millis(if block == 0 { 100 } else { 5000 }),
            ..Default::default()
        };
        let binder = jetstream_pull::BindOnlyConsumer::new(
            async_nats::jetstream::new(nats.client.clone()),
            logs.stream,
            state.durable.clone(),
            config,
        )
        .unwrap();
        state.session = Some(binder.into_session_with_retry(true).await.unwrap());
    }
    assert!(bindings.iter().all(|b| b.session.is_some()));
    let first = bindings[0].session.as_mut().unwrap();
    assert_eq!(first.progress_interval(), Duration::from_millis(100));
    let mut raised = first.config().clone();
    raised.in_progress_interval = Duration::from_secs(5);
    first.update_pull_config(raised);
    assert_eq!(first.progress_interval(), Duration::from_millis(200));
    let mut held = HashMap::new();
    held.insert(
        0,
        BlockLease {
            block_id: 0,
            owner_id: "tw-0:core-0".to_owned(),
            fencing_token: 3,
            revision: 3,
            returned: Default::default(),
            expires_at_unix_ms: u64::MAX,
        },
    );
    held.insert(
        2,
        BlockLease {
            block_id: 2,
            owner_id: "tw-0:core-0".to_owned(),
            fencing_token: 4,
            revision: 4,
            returned: Default::default(),
            expires_at_unix_ms: u64::MAX,
        },
    );
    let sibling = bindings[1].session.as_mut().expect("block 2 stays bound");
    assert_eq!(sibling.progress_interval(), Duration::from_millis(200));
    assert_eq!(sibling.next_heartbeat(), None);
    let publisher = async_nats::connect(&nats.url).await.unwrap();
    publisher
        .publish("logs.v1.b002.example", "ok".into())
        .await
        .unwrap();
    publisher.flush().await.unwrap();
    sibling.pull(1, 1 << 20).await.unwrap().unwrap();
    let delivery = sibling.next_message().await.unwrap().unwrap();
    assert_eq!(delivery.message.payload.as_ref(), b"ok");
    assert!(sibling.next_heartbeat().is_some());
    let (_tx, mut stop) = tokio::sync::watch::channel(false);
    let mut first = bindings[0].session.take().unwrap();
    publisher
        .publish("logs.v1.b000.example", "other".into())
        .await
        .unwrap();
    publisher.flush().await.unwrap();
    let slow_pull = async {
        tokio::time::sleep(Duration::from_millis(650)).await;
        first.pull(1, 1 << 20).await.unwrap().unwrap();
        first.next_message().await.unwrap().unwrap()
    };
    let other = super::super::acks::broker_wait(
        &mut bindings,
        &mut stop,
        false,
        Instant::now() + Duration::from_secs(2),
        slow_pull,
    )
    .await
    .unwrap();
    let mut batcher = first.create_ack_batcher();
    batcher.queue_ack(other.handle);
    let slow_ack = async {
        tokio::time::sleep(Duration::from_millis(650)).await;
        batcher.flush().await.unwrap()
    };
    let report = super::super::acks::broker_wait(
        &mut bindings,
        &mut stop,
        false,
        Instant::now() + Duration::from_secs(2),
        slow_ack,
    )
    .await
    .unwrap();
    assert_eq!(report.acks_sent, 1);
    bindings[0].session = Some(first);
    revoke_blocks(&mut held, &[0], &mut bindings, Instant::now());
    assert!(!held.contains_key(&0));
    assert!(held.contains_key(&2));
    assert!(bindings[0].session.is_none());
    super::super::acks::with_progress(
        &mut bindings,
        Instant::now() + Duration::from_secs(2),
        tokio::time::sleep(Duration::from_millis(650)),
    )
    .await;
    publisher
        .publish("logs.v1.b002.example", "second".into())
        .await
        .unwrap();
    publisher.flush().await.unwrap();
    let sibling = bindings[1].session.as_mut().unwrap();
    sibling.pull(1, 1 << 20).await.unwrap().unwrap();
    let next = sibling.next_message().await.unwrap().unwrap();
    assert_eq!(next.message.payload.as_ref(), b"second");
}

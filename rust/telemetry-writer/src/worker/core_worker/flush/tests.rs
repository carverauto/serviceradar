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

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use bytes::Bytes;
use jetstream_pull::AckHandle;
use serviceradar_starrocks_load::{AdaptiveAdmission, AdmissionConfig};

use super::*;
use crate::coalescer::TableCoalescer;
use crate::tables::TableId;

/// Fails with scripted transient/overload errors first, then rejects any body
/// containing `POISON`, then stores. Records every stored body.
struct FakeStore {
    scripted: VecDeque<StoreFailure>,
    stored: Vec<Bytes>,
}

impl FakeStore {
    fn new(scripted: Vec<StoreFailure>) -> Self {
        Self {
            scripted: scripted.into(),
            stored: Vec::new(),
        }
    }
}

impl TableStore for FakeStore {
    async fn store(&mut self, _: TableId, body: Bytes, rows: usize) -> Result<StoreResult, StoreFailure> {
        if let Some(failure) = self.scripted.pop_front() {
            return Err(failure);
        }
        if body.windows(6).any(|w| w == b"POISON") {
            return Err(StoreFailure::Data("value out of range".to_owned()));
        }
        self.stored.push(body);
        Ok(StoreResult { rows: rows as u64, ..Default::default() })
    }

    async fn probe(&mut self) -> bool {
        true
    }
}

fn handle(seq: u64) -> AckHandle {
    AckHandle::from_parts(
        Subject::from(format!("$JS.ACK.events.c.1.{seq}.{seq}.0.0")),
        "events",
        "serviceradar-event-writer-logs",
        seq,
        seq,
        1,
        64,
        AckPolicy::Explicit,
    )
}

fn admission() -> AdaptiveAdmission {
    AdaptiveAdmission::new(AdmissionConfig {
        min_concurrency: 1,
        max_concurrency: 8,
        initial_concurrency: 8,
        success_streak_to_increase: 4,
    })
}

const NO_WAIT: Backoff = Backoff {
    initial: Duration::ZERO,
    max: Duration::ZERO,
};

/// Registers one sealed message per row body and coalesces them into one batch.
fn batch_of(tracker: &mut MessageBatchTracker, rows: &[&str]) -> (TableBuffer, Vec<u32>) {
    let mut coalescer = TableCoalescer::new(TableId::Logs);
    let now = Instant::now();
    let mut ids = Vec::new();
    for (i, row) in rows.iter().enumerate() {
        let msg_idx = tracker.register(handle(i as u64 + 1));
        tracker.add_table_loads(msg_idx, 1);
        coalescer.push(msg_idx, 1, Bytes::from(format!("{row}\x1e")), now);
        tracker.seal(msg_idx);
        ids.push(msg_idx);
    }
    (coalescer.take_batch().expect("batch"), ids)
}

#[tokio::test]
async fn nothing_is_ack_ready_until_the_store_commits() {
    let mut tracker = MessageBatchTracker::new();
    let (batch, _) = batch_of(&mut tracker, &["row-a", "row-b"]);
    let mut store = FakeStore::new(vec![
        StoreFailure::Transient("connection refused".to_owned()),
        StoreFailure::Overload("too many versions".to_owned()),
    ]);
    let mut adm = admission();
    let mut load = PendingLoad::new(batch, Instant::now());

    for _ in 0..2 {
        let step = advance(&mut store, &mut load, &mut adm, 8, NO_WAIT).await;
        assert!(
            matches!(step, Step::RetryAt(_)),
            "a failed load must be retried"
        );
        assert_eq!(tracker.ready_count(), 0, "no ack before a committed store");
        assert_eq!(
            tracker.pending_count(),
            2,
            "messages stay held while retrying"
        );
        assert!(store.stored.is_empty());
    }
    assert!(
        adm.current_limit() < 8,
        "overload must lower load concurrency"
    );

    let Step::Done(outcome) = advance(&mut store, &mut load, &mut adm, 8, NO_WAIT).await else {
        panic!("third attempt stores the batch");
    };
    assert_eq!(outcome.stored_rows, 2);
    assert!(apply_outcome(&mut tracker, &load.batch, &outcome).is_empty());
    assert_eq!(tracker.ready_count(), 2);
    assert_eq!(store.stored.len(), 1);
}

#[tokio::test]
async fn data_rejection_isolates_poison_and_stores_the_rest() {
    let mut tracker = MessageBatchTracker::new();
    let (batch, ids) = batch_of(&mut tracker, &["ok-1", "POISON", "ok-2", "ok-3"]);
    let mut store = FakeStore::new(Vec::new());
    let mut adm = admission();
    let mut load = PendingLoad::new(batch, Instant::now());

    let Step::Done(outcome) = advance(&mut store, &mut load, &mut adm, 8, NO_WAIT).await else {
        panic!("data errors never wait");
    };
    assert_eq!(outcome.stored_rows, 3);
    let poison = apply_outcome(&mut tracker, &load.batch, &outcome);
    assert_eq!(poison.len(), 1);
    assert_eq!(poison[0].0, ids[1]);
    assert_eq!(
        tracker.ready_count(),
        3,
        "healthy messages become ack-ready"
    );
    let poisoned = tracker
        .get(ids[1])
        .expect("poison message stays held for its dead letter");
    assert_eq!(poisoned.pending_table_loads, 1);
    assert!(
        store
            .stored
            .iter()
            .all(|b| !b.windows(6).any(|w| w == b"POISON")),
        "the rejected row is never stored"
    );
}

#[tokio::test]
async fn a_retry_after_partial_progress_does_not_reload_stored_halves() {
    let mut tracker = MessageBatchTracker::new();
    let (batch, _) = batch_of(&mut tracker, &["POISON", "ok-1"]);
    let mut store = FakeStore::new(Vec::new());
    let mut adm = admission();
    let mut load = PendingLoad::new(batch, Instant::now());
    store
        .scripted
        .extend([StoreFailure::Data("bad row".to_owned())]);
    let Step::Done(outcome) = advance(&mut store, &mut load, &mut adm, 8, NO_WAIT).await else {
        panic!("classified");
    };
    assert_eq!(outcome.healthy, vec![1]);
    assert_eq!(outcome.poison.len(), 1);
    assert_eq!(store.stored.len(), 1);
}

#[test]
fn backoff_grows_and_caps() {
    let b = Backoff::new(Duration::from_millis(100), Duration::from_secs(1));
    assert_eq!(b.delay(0), Duration::from_millis(100));
    assert_eq!(b.delay(2), Duration::from_millis(400));
    assert_eq!(b.delay(30), Duration::from_secs(1));
}

#[test]
fn duplicates_settle_without_crediting_the_wrong_dataset() {
    let mut tracker = MessageBatchTracker::new();
    let (mut batch, _) = batch_of(&mut tracker, &["duplicate", "new"]);
    batch.format = crate::arena::SinkFormat::CnpgBinaryCopy;
    batch.contributions[0].dataset = DatasetId::Falco;
    batch.contributions[1].dataset = DatasetId::SnmpTraps;
    let mut load = PendingLoad::new(batch, Instant::now());
    let mut adm = admission();
    for inserted in [0, 1] {
        assert!(adm.try_acquire());
        let range = load.next_range().unwrap();
        assert_eq!(range.len(), 1);
        assert!(apply_attempt_result(&mut load, range, Ok(StoreResult { rows: inserted, ..Default::default() }), &mut adm, 8, NO_WAIT).is_none());
    }
    load.outcome.healthy = load.plan.healthy_indices;
    assert!(apply_outcome(&mut tracker, &load.batch, &load.outcome).is_empty());
    assert_eq!(tracker.ready_count(), 2);
    assert_eq!(load.outcome.stored_rows, 1);
    assert_eq!(load.outcome.by_source[DatasetId::Falco as usize], None);
    assert_eq!(load.outcome.by_source[DatasetId::SnmpTraps as usize], Some((DatasetId::SnmpTraps, 1)));
}

#[test]
fn mixed_inserts_notify_only_new_healthy_rows() {
    let mut c = TableCoalescer::with_format(TableId::Events, crate::arena::SinkFormat::CnpgBinaryCopy);
    for id in 1..=3 {
        c.push(id, 1, Bytes::from_static(b"row"), Instant::now());
        c.record_text(id, &format!(r#"{{"id":"{id}"}}"#));
    }
    let batch = c.take_batch().unwrap();
    let mut outcome = BatchOutcome {
        healthy: vec![0, 2],
        poison: vec![(1, "bad".into())],
        ..Default::default()
    };
    assert_eq!(notification_summary(&batch, &outcome), None);
    outcome.stored_rows = 1;
    outcome.inserted_keys.insert("3".into());
    let partial = notification_summary(&batch, &outcome).unwrap();
    assert_eq!(serde_json::from_str::<serde_json::Value>(&partial).unwrap(),
        serde_json::json!({"event_count": 1, "rows": [{"id": "3"}]}));
    outcome.inserted_keys.insert("1".into());
    outcome.stored_rows = 2;
    let full = notification_summary(&batch, &outcome).unwrap();
    assert_eq!(serde_json::from_str::<serde_json::Value>(&full).unwrap(),
        serde_json::json!({"event_count": 2, "rows": [{"id": "1"}, {"id": "3"}]}));
}

#[test]
fn replayed_rows_do_not_spend_the_committed_notification_allowance() {
    for (table, replays) in [(TableId::Events, 16), (TableId::DeviceAvailabilityTransitions, 513)] {
        let mut c = TableCoalescer::with_format(table, crate::arena::SinkFormat::CnpgBinaryCopy);
        for id in 0..=replays {
            c.push(id, 1, Bytes::from_static(b"row"), Instant::now());
            let key = if id == replays { "new".to_owned() } else { format!("old-{id}") };
            if table == TableId::Events {
                c.record_text(id, &format!(r#"{{"id":"{key}"}}"#));
            } else {
                c.record_text(id, &key);
            }
        }
        let outcome = BatchOutcome {
            stored_rows: 1,
            inserted_keys: ["new".to_owned()].into(),
            ..Default::default()
        };
        let json = notification_summary(&c.take_batch().unwrap(), &outcome).unwrap();
        let actual: serde_json::Value = serde_json::from_str(&json).unwrap();
        if table == TableId::Events {
            assert_eq!(actual, serde_json::json!({"event_count": 1, "rows": [{"id": "new"}]}));
        } else {
            assert_eq!(actual, serde_json::json!({"device_uids": ["new"]}));
        }
    }
}

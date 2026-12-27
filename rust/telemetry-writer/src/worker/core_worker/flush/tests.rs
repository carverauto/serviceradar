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

use std::cell::RefCell;
use std::collections::VecDeque;
use std::rc::Rc;
use std::time::{Duration, Instant};

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use bytes::Bytes;
use jetstream_pull::AckHandle;
use serviceradar_starrocks_load::{AdaptiveAdmission, AdmissionConfig};

use super::*;
use crate::coalescer::TableCoalescer;
use crate::tables::TableId;

#[derive(Clone, Default)]
struct FakeStore(Rc<RefCell<History>>);

#[derive(Default)]
struct History {
    scripted: VecDeque<Option<StoreFailure>>,
    attempted: Vec<Bytes>,
    stored: Vec<Bytes>,
}

impl TableStore for FakeStore {
    async fn store(
        &mut self,
        _: TableId,
        body: Bytes,
        rows: usize,
    ) -> Result<StoreResult, StoreFailure> {
        let mut history = self.0.borrow_mut();
        history.attempted.push(body.clone());
        if let Some(Some(failure)) = history.scripted.pop_front() {
            return Err(failure);
        }
        if body.windows(6).any(|w| w == b"POISON") {
            return Err(StoreFailure::Data("value out of range".to_owned()));
        }
        history.stored.push(body);
        Ok(StoreResult {
            rows: rows as u64,
            ..Default::default()
        })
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
async fn production_scheduler_retries_only_uncommitted_ranges() {
    use crate::worker::{WorkerPool, WriterConfig};
    let nats = crate::test_nats::start_nats().await;
    let mut cfg = WriterConfig::default_with_nats(&nats.url);
    cfg.worker_count = 1;
    cfg.ordered_block_ids = vec![0];
    let pool = WorkerPool::new(cfg.clone());
    let mut worker = CoreWorker::new(
        0,
        cfg,
        pool.snapshots(),
        pool.epochs(),
        pool.cutover_gate(),
        pool.health_state(),
        pool.shutdown_signal(),
    );
    let mut io = Io {
        client: nats.client.clone(),
        js: nats.js.clone(),
        store: FakeStore::default(),
    };
    let idx = TableId::Logs.index();
    worker.admission[idx] = admission();
    worker.admission_max[idx] = 8;
    worker.backoff = NO_WAIT;
    let (batch, ids) = batch_of(&mut worker.tracker, &["left", "right", "POISON", "last"]);
    worker
        .pending_loads
        .push_back(PendingLoad::new(batch, Instant::now()));
    io.store.0.borrow_mut().scripted.extend([
        Some(StoreFailure::Overload("busy".into())),
        None,
        None,
        Some(StoreFailure::Transient("connection refused".into())),
    ]);
    tokio::task::LocalSet::new()
        .run_until(async {
            tokio::time::timeout(Duration::from_secs(2), async {
                while !worker.pending_loads.is_empty() || !worker.in_flight_loads.is_empty() {
                    worker.advance_loads_with_deadline(&mut io, None).await;
                    if io.store.0.borrow().stored.len() < 2 {
                        assert_eq!(worker.tracker.ready_count(), 0);
                        assert_eq!(worker.tracker.pending_count(), 4);
                    }
                    tokio::task::yield_now().await;
                }
            })
            .await
            .expect("all ranges classified");
        })
        .await;
    assert!(worker.admission[idx].current_limit() < 8);
    assert_eq!(worker.admission[idx].in_flight(), 0);
    let history = io.store.0.borrow();
    let whole = "left\x1eright\x1ePOISON\x1elast\x1e";
    let left = "left\x1eright\x1e";
    let right = "POISON\x1elast\x1e";
    assert_eq!(
        history.attempted,
        [whole, whole, left, right, right, "POISON\x1e", "last\x1e"]
            .map(Bytes::from)
            .to_vec()
    );
    assert_eq!(
        history.stored,
        vec![Bytes::from(left), Bytes::from("last\x1e")]
    );
    assert_eq!(worker.metrics.rows_stored.load(Ordering::Relaxed), 3);
    assert_eq!(worker.tracker.ready_count(), 3);
    assert_eq!(worker.tracker.get(ids[2]).unwrap().pending_table_loads, 1);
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
    let mut table =
        TableCoalescer::with_format(TableId::Logs, crate::arena::SinkFormat::CnpgBinaryCopy);
    let now = Instant::now();
    for (i, byte) in b"a1b2c3d4".iter().enumerate() {
        let dataset = if i.is_multiple_of(2) {
            DatasetId::Falco
        } else {
            DatasetId::SnmpTraps
        };
        let id = tracker.register(handle(i as u64 + 1));
        tracker.add_table_loads(id, 1);
        table.push_slice(dataset, id, 1, &[*byte], now);
        tracker.seal(id);
    }
    let mut load = PendingLoad::new(table.take_batch().unwrap(), now);
    let mut adm = admission();
    for (body, inserted) in [(b"abcd", 0), (b"1234", 3)] {
        assert!(adm.try_acquire());
        let range = load.next_range().unwrap();
        assert_eq!(range.len(), 4);
        let bytes = load.batch.materialize_range_bytes(range);
        assert_eq!(&bytes[19..bytes.len() - 2], body);
        apply_attempt_result(
            &mut load,
            range,
            Ok(StoreResult {
                rows: inserted,
                ..Default::default()
            }),
            &mut adm,
            8,
            NO_WAIT,
        );
    }
    assert!(load.next_range().is_none());
    load.outcome.healthy = load.plan.healthy_indices;
    assert!(apply_outcome(&mut tracker, &load.batch, &load.outcome).is_empty());
    assert_eq!(tracker.ready_count(), 8);
    assert_eq!(load.outcome.stored_rows, 3);
    assert_eq!(load.outcome.by_source[DatasetId::Falco as usize], None);
    assert_eq!(
        load.outcome.by_source[DatasetId::SnmpTraps as usize],
        Some((DatasetId::SnmpTraps, 3))
    );
}

#[test]
fn mixed_inserts_notify_only_new_healthy_rows() {
    let mut c =
        TableCoalescer::with_format(TableId::Events, crate::arena::SinkFormat::CnpgBinaryCopy);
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
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&partial).unwrap(),
        serde_json::json!({"event_count": 1, "rows": [{"id": "3"}]})
    );
    outcome.inserted_keys.insert("1".into());
    outcome.stored_rows = 2;
    let full = notification_summary(&batch, &outcome).unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&full).unwrap(),
        serde_json::json!({"event_count": 2, "rows": [{"id": "1"}, {"id": "3"}]})
    );
}

#[test]
fn replayed_rows_do_not_spend_the_committed_notification_allowance() {
    for (table, replays) in [
        (TableId::Events, 16),
        (TableId::DeviceAvailabilityTransitions, 513),
    ] {
        let mut c = TableCoalescer::with_format(table, crate::arena::SinkFormat::CnpgBinaryCopy);
        for id in 0..=replays {
            c.push(id, 1, Bytes::from_static(b"row"), Instant::now());
            let key = if id == replays {
                "new".to_owned()
            } else {
                format!("old-{id}")
            };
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
            assert_eq!(
                actual,
                serde_json::json!({"event_count": 1, "rows": [{"id": "new"}]})
            );
        } else {
            assert_eq!(actual, serde_json::json!({"device_uids": ["new"]}));
        }
    }
}

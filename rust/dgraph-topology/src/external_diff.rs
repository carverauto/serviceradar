/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Change-only planning for external topology writes.
//!
//! Horizon re-publishes its whole topology every snapshot, so nearly every
//! entity it asserts is already stored with the same values. Dgraph does not
//! skip a `set` whose value is unchanged: it records a new posting for the
//! entity's data key and, for an indexed predicate, rewrites the index key for
//! that value. The index keys of low-cardinality predicates (`dgraph.type`,
//! `*.stale`, `*.ingestor`, `topo.kind`, the hour buckets of `*.last_seen`)
//! and the reverse keys of `topo.src`/`topo.dst` are shared by every entity
//! that carries the value, so a blind re-assertion rewrites a handful of very
//! large keys per entity per snapshot. This module compares what a snapshot
//! asserts with what is stored and emits only the predicates whose value
//! differs.
//!
//! The assertion expiry can advance even when the observation time stays
//! fixed. The stored expiry carries one full TTL of slack, and the lease is
//! rewritten only once the asserted expiry reaches the stored one. The stored
//! expiry is therefore never earlier than the asserted expiry, so a coarse
//! refresh cannot let the TTL prune delete an entity that a current snapshot
//! still asserts, and transient edges that flicker across a single TTL window
//! do not churn UIDs and Badger tombstones. Entities without an explicit
//! `expires_at` refresh `last_seen` on a shorter interval (a third of the
//! lesser of the snapshot TTL and [`DEFAULT_EXTERNAL_TTL_SECS`]) so they renew
//! safely before the fallback `last_seen` prune fires. A due refresh rewrites
//! `last_seen` only when the assertion's observation time is later than the
//! stored one, so it never moves backwards and an unchanged observation is not
//! rewritten.
//!
//! Volatile edge telemetry (`topo.avg_rtt_us`, `topo.loss_pct`) jitters on
//! every snapshot. Between lease refreshes, sub-threshold jitter is ignored so
//! minor microsecond RTT drift does not force a Dgraph commit across every
//! chunk; material changes write immediately, and due lease refreshes always
//! flush the exact latest value.

use chrono::{DateTime, Duration, SecondsFormat, Utc};
use serde_json::{Map, Value, json};

use crate::external_writes::DEFAULT_EXTERNAL_TTL_SECS;

/// Minimum absolute RTT shift (1 ms) required to trigger an immediate write
/// between lease refreshes; must also meet [`RTT_RELATIVE_DEADBAND_RATIO`]
/// (transitions to/from 0 always write).
const RTT_ABS_DEADBAND_US: f64 = 1_000.0;

/// Minimum relative RTT shift (1/10 = 10%) required alongside
/// [`RTT_ABS_DEADBAND_US`] to trigger an immediate write between lease
/// refreshes.
const RTT_RELATIVE_DEADBAND_RATIO: f64 = 0.10;

/// Minimum packet-loss shift (percentage points) required to trigger an
/// immediate write between lease refreshes (transitions to/from 0 always write).
const LOSS_ABS_DEADBAND_PCT: f64 = 0.5;

/// A stored entity as read back from Dgraph: predicate name to JSON value.
pub(crate) type Row = Map<String, Value>;

/// What a write asserts about one external entity.
#[derive(Debug, Clone)]
pub(crate) struct DesiredEntity {
    /// Every non-lease predicate the entity is created with, including
    /// `dgraph.type`. Absent optional fields are left out, which leaves the
    /// stored value untouched.
    pub content: Row,
    pub last_seen_pred: &'static str,
    pub expires_pred: &'static str,
    pub last_seen: String,
    pub expires_at: Option<String>,
    pub ttl_secs: i64,
}

impl DesiredEntity {
    /// Full record for an entity that does not exist yet.
    pub(crate) fn create_payload(&self, uid: &str) -> Row {
        let mut obj = self.content.clone();
        obj.insert("uid".to_string(), json!(uid));
        self.put_lease(&mut obj, None);
        obj
    }

    /// Predicates of an existing entity whose stored value differs from this
    /// assertion, plus the lease when it is due. Empty when nothing changed.
    pub(crate) fn changed_fields(&self, current: &Row) -> Row {
        let lease_due = self.lease_due(current);
        let mut changed = Row::new();
        for (pred, value) in &self.content {
            let unchanged = if pred == "dgraph.type" {
                type_present(current.get(pred), value)
            } else {
                current
                    .get(pred)
                    .is_some_and(|cur| field_unchanged(pred, cur, value, lease_due))
            };
            if !unchanged {
                changed.insert(pred.clone(), value.clone());
            }
        }
        if lease_due {
            self.put_lease(&mut changed, Some(current));
        }
        changed
    }

    fn expiry_slack(&self) -> Duration {
        Duration::seconds(self.ttl_secs.max(1))
    }

    fn fallback_refresh_interval(&self) -> Duration {
        Duration::seconds((self.ttl_secs.min(DEFAULT_EXTERNAL_TTL_SECS) / 3).max(1))
    }

    fn put_lease(&self, obj: &mut Row, current: Option<&Row>) {
        if current.is_none_or(|row| self.last_seen_advances(row)) {
            obj.insert(self.last_seen_pred.to_string(), json!(self.last_seen));
        }
        if let Some(expires_at) = &self.expires_at {
            let stored = parse_ts(expires_at).map_or_else(
                || expires_at.clone(),
                |exp| format_ts(exp + self.expiry_slack()),
            );
            obj.insert(self.expires_pred.to_string(), json!(stored));
        }
    }

    fn last_seen_advances(&self, current: &Row) -> bool {
        let stored = current
            .get(self.last_seen_pred)
            .and_then(Value::as_str)
            .and_then(parse_ts);
        match (parse_ts(&self.last_seen), stored) {
            (Some(desired), Some(stored)) => desired > stored,
            (_, None) => true,
            (None, Some(_)) => false,
        }
    }

    fn lease_due(&self, current: &Row) -> bool {
        let stored_expiry = current.get(self.expires_pred).and_then(Value::as_str);
        if let Some(expires_at) = &self.expires_at {
            return match (parse_ts(expires_at), stored_expiry.and_then(parse_ts)) {
                (Some(desired), Some(stored)) => desired >= stored,
                (None, _) => stored_expiry != Some(expires_at.as_str()),
                (Some(_), None) => true,
            };
        }
        let stored_seen = current
            .get(self.last_seen_pred)
            .and_then(Value::as_str)
            .and_then(parse_ts);
        match (parse_ts(&self.last_seen), stored_seen) {
            (Some(desired), Some(stored)) => desired - stored >= self.fallback_refresh_interval(),
            (_, None) => true,
            (None, Some(_)) => false,
        }
    }
}

/// `dgraph.type` is a list; asserting a type that is already listed is a no-op.
fn type_present(current: Option<&Value>, wanted: &Value) -> bool {
    match current {
        Some(Value::Array(types)) => types.contains(wanted),
        Some(single) => single == wanted,
        None => false,
    }
}

/// Compare a stored predicate value with the asserted value. Between lease
/// refreshes, volatile telemetry predicates (`topo.avg_rtt_us`,
/// `topo.loss_pct`) apply a deadband so routine microsecond jitter does not
/// trigger commits on every snapshot; a due lease refresh always compares
/// exact values so the latest reading is persisted.
fn field_unchanged(pred: &str, current: &Value, wanted: &Value, lease_due: bool) -> bool {
    if values_equal(current, wanted) {
        return true;
    }
    if lease_due {
        return false;
    }
    match (pred, current.as_f64(), wanted.as_f64()) {
        ("topo.avg_rtt_us", Some(cur), Some(want)) => {
            if (cur == 0.0) != (want == 0.0) {
                return false;
            }
            let diff = (want - cur).abs();
            diff < RTT_ABS_DEADBAND_US || diff < cur.abs() * RTT_RELATIVE_DEADBAND_RATIO
        }
        ("topo.loss_pct", Some(cur), Some(want)) => {
            if (cur == 0.0) != (want == 0.0) {
                return false;
            }
            (want - cur).abs() < LOSS_ABS_DEADBAND_PCT
        }
        _ => false,
    }
}

/// Dgraph serializes a float with an integral value without a fraction, so
/// numbers are compared by value rather than by JSON representation.
fn values_equal(current: &Value, wanted: &Value) -> bool {
    match (current, wanted) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        _ => current == wanted,
    }
}

fn parse_ts(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw.trim())
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

fn format_ts(ts: DateTime<Utc>) -> String {
    ts.to_rfc3339_opts(SecondsFormat::AutoSi, true)
}

/// Whether a stored `[uid]` edge list already points at `uid`.
pub(crate) fn uid_list_contains(current: &Row, pred: &str, uid: &str) -> bool {
    current
        .get(pred)
        .and_then(Value::as_array)
        .is_some_and(|items| {
            items
                .iter()
                .any(|item| item.get("uid").and_then(Value::as_str) == Some(uid))
        })
}

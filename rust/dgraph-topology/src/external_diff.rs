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
//! `last_seen`/`expires_at` advance on every snapshot by construction, so they
//! are refreshed as a lease rather than diffed: the stored expiry carries a
//! slack of a third of the TTL, and the lease is rewritten only once a
//! snapshot's own expiry reaches the stored one. The stored expiry is
//! therefore never earlier than the expiry of the latest assertion, so a
//! coarse refresh cannot let the TTL prune delete an entity that a current
//! snapshot still asserts. A due refresh rewrites `last_seen` only when the
//! assertion's observation time is later than the stored one, so it never
//! moves backwards and an unchanged observation is not rewritten.

use chrono::{DateTime, Duration, SecondsFormat, Utc};
use serde_json::{Map, Value, json};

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
        let mut changed = Row::new();
        for (pred, value) in &self.content {
            let unchanged = if pred == "dgraph.type" {
                type_present(current.get(pred), value)
            } else {
                current
                    .get(pred)
                    .is_some_and(|cur| values_equal(cur, value))
            };
            if !unchanged {
                changed.insert(pred.clone(), value.clone());
            }
        }
        if self.lease_due(current) {
            self.put_lease(&mut changed, Some(current));
        }
        changed
    }

    fn slack(&self) -> Duration {
        Duration::seconds((self.ttl_secs / 3).max(1))
    }

    fn put_lease(&self, obj: &mut Row, current: Option<&Row>) {
        if current.is_none_or(|row| self.last_seen_advances(row)) {
            obj.insert(self.last_seen_pred.to_string(), json!(self.last_seen));
        }
        if let Some(expires_at) = &self.expires_at {
            let stored = parse_ts(expires_at)
                .map_or_else(|| expires_at.clone(), |exp| format_ts(exp + self.slack()));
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
            (Some(desired), Some(stored)) => desired - stored >= self.slack(),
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

//! Equality, trie, and severity-floor lookup buckets for [`super::CompiledRuleIndex`].

use std::collections::HashMap;

use serde_json::{Map, Value};

use crate::matcher::is_always_true;
use crate::model::{RecordView, Signal};
use crate::trie::SubjectTrie;

#[derive(Default)]
pub(super) struct LookupBuckets {
    subject_trie: SubjectTrie,
    service_name: HashMap<String, Vec<usize>>,
    metric_name: HashMap<String, Vec<usize>>,
    event_type: HashMap<String, Vec<usize>>,
    device_uid: HashMap<String, Vec<usize>>,
    /// Sorted ascending by floor value `(min_severity, rule_idx)`.
    severity_floors: Vec<(f64, usize)>,
    /// Rules whose sole anchor is `severity_number_min` must also be checked
    /// when a record omits `severity_number` (Elixir parity).
    missing_severity_fallback: Vec<usize>,
    catch_all: Vec<usize>,
}

impl LookupBuckets {
    pub(super) fn may_match_metric(&self, name: &str) -> bool {
        !self.catch_all.is_empty()
            || !self.device_uid.is_empty()
            || bucket_entries(&self.metric_name, name).is_some()
    }

    pub(super) fn finalize(&mut self) {
        self.severity_floors
            .sort_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    }

    /// Indexes a single match clause under its most selective enforced anchor.
    ///
    /// Only anchors that the target signal's predicate actually enforces are
    /// used, so zero false negatives are guaranteed.
    /// Returns `true` if the clause landed in `catch_all`.
    pub(super) fn index_clause(
        &mut self,
        match_clause: &Map<String, Value>,
        signal: Option<Signal>,
        rule_idx: usize,
    ) -> bool {
        if is_always_true(match_clause) || match_clause.is_empty() {
            self.catch_all.push(rule_idx);
            return true;
        }

        match signal {
            Some(Signal::Metric) => {
                if insert_string_bucket(
                    &mut self.metric_name,
                    match_clause.get("metric_name"),
                    rule_idx,
                ) {
                    return false;
                }
                if insert_string_bucket(
                    &mut self.device_uid,
                    match_clause.get("device_id"),
                    rule_idx,
                ) {
                    return false;
                }
                self.catch_all.push(rule_idx);
                true
            }
            Some(Signal::Event) | Some(Signal::Log) | None => {
                if let Some(prefix) = match_clause.get("subject_prefix").and_then(Value::as_str)
                    && !prefix.is_empty()
                {
                    self.subject_trie.insert_prefix(prefix, rule_idx);
                    return false;
                }
                // For promotion rules (`signal == None`), top-level `event_type`
                // matches either `event_type` or `event.type`, so only index
                // `attribute_equals.event_type` on stateful rules (where it is exact).
                if signal.is_some()
                    && let Some(attrs) = match_clause
                        .get("attribute_equals")
                        .and_then(Value::as_object)
                    && insert_string_bucket(&mut self.event_type, attrs.get("event_type"), rule_idx)
                {
                    return false;
                }
                if insert_string_bucket(
                    &mut self.service_name,
                    match_clause.get("service_name"),
                    rule_idx,
                ) {
                    return false;
                }
                if let Some(min) = match_clause
                    .get("severity_number_min")
                    .and_then(Value::as_f64)
                {
                    self.severity_floors.push((min, rule_idx));
                    self.missing_severity_fallback.push(rule_idx);
                    return false;
                }

                self.catch_all.push(rule_idx);
                true
            }
        }
    }

    pub(super) fn collect_candidates(
        &self,
        record: &RecordView<'_>,
        num_rules: usize,
        out: &mut Vec<usize>,
    ) {
        out.clear();
        out.extend_from_slice(&self.catch_all);

        if let Some(subject) = record.subject {
            self.subject_trie.lookup(subject, out);
        }
        if let Some(service) = record.service_name {
            lookup_ci(&self.service_name, service, out);
        }
        if let Some(metric) = record.metric_name {
            lookup_ci(&self.metric_name, metric, out);
        }
        if let Some(event_type) = record.event_type {
            lookup_ci(&self.event_type, event_type, out);
        }
        if let Some(device_uid) = record.device_uid {
            lookup_ci(&self.device_uid, device_uid, out);
        }
        if let Some(severity) = record.severity_id {
            for &(floor, idx) in &self.severity_floors {
                if floor <= severity {
                    out.push(idx);
                } else {
                    break;
                }
            }
        } else {
            out.extend_from_slice(&self.missing_severity_fallback);
        }

        // Deduplicate while preserving ascending rule order (rules are stored sorted
        // by `(priority, original_index)`).
        if out.len() > 1 {
            out.sort_unstable();
            out.dedup();
        }
        debug_assert!(out.iter().all(|&i| i < num_rules));
    }
}

/// Buckets a rule under a string anchor, or each element of an all-string
/// array anchor. Any other shape (a null or non-string element, a nested
/// array, an empty array) is not indexable and leaves the bucket untouched.
fn insert_string_bucket(
    bucket: &mut HashMap<String, Vec<usize>>,
    value: Option<&Value>,
    rule_idx: usize,
) -> bool {
    match value {
        Some(Value::String(s)) => {
            bucket
                .entry(s.chars().flat_map(char::to_lowercase).collect())
                .or_default()
                .push(rule_idx);
            true
        }
        Some(Value::Array(items)) if !items.is_empty() && items.iter().all(Value::is_string) => {
            for s in items.iter().filter_map(Value::as_str) {
                bucket
                    .entry(s.chars().flat_map(char::to_lowercase).collect())
                    .or_default()
                    .push(rule_idx);
            }
            true
        }
        _ => false,
    }
}

fn lookup_ci(bucket: &HashMap<String, Vec<usize>>, value: &str, out: &mut Vec<usize>) {
    if let Some(entries) = bucket_entries(bucket, value) {
        out.extend_from_slice(entries);
    }
}

fn bucket_entries<'a>(
    bucket: &'a HashMap<String, Vec<usize>>,
    value: &str,
) -> Option<&'a Vec<usize>> {
    if bucket.is_empty() {
        return None;
    }
    if value.is_ascii() && value.len() <= 256 {
        if !value.bytes().any(|b| b.is_ascii_uppercase()) {
            return bucket.get(value);
        }
        let mut bytes = [0; 256];
        let key = &mut bytes[..value.len()];
        key.copy_from_slice(value.as_bytes());
        key.make_ascii_lowercase();
        return bucket.get(std::str::from_utf8(key).unwrap());
    }
    bucket.iter().find_map(|(key, entries)| {
        key.chars()
            .eq(value.chars().flat_map(char::to_lowercase))
            .then_some(entries)
    })
}

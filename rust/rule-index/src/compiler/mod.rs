//! Compiles a [`RuleSetSnapshot`] into immutable per-signal indexes.

mod buckets;

use std::sync::Arc;

use serde_json::{Map, Value};

use self::buckets::LookupBuckets;
use crate::matcher::{
    CompiledPredicates, anomaly_open_rule, build_group, collect_read_fields, event_matches_with,
    is_always_true, log_matches_with, match_subject_prefix, metric_condition_result,
    metric_matches_with,
};
use crate::model::{
    CandidateMatch, IndexError, LogMatchOutput, PromotionMatch, PromotionRule, RecordView,
    RuleSetSnapshot, StatefulRule,
};
use crate::promotion::{
    promotion_match_clause_matches_with, resolve_promotion_severity, should_create_promotion_alert,
};

/// Diagnostic counts describing a compiled index.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IndexStats {
    pub version: u64,
    pub event_rules: usize,
    pub metric_rules: usize,
    pub log_rules: usize,
    pub promotion_rules: usize,
    pub catch_all_rules: usize,
}

struct CompiledStatefulRule {
    rule: StatefulRule,
    predicates: CompiledPredicates,
    recovery_predicates: Option<CompiledPredicates>,
    anomaly_open: bool,
    read_fields: Arc<[String]>,
}

struct CompiledPromotionRule {
    rule: PromotionRule,
    predicates: CompiledPredicates,
    read_fields: Arc<[String]>,
}

/// Immutable compiled rule index for events, metrics, logs, and log promotions.
pub struct CompiledRuleIndex {
    version: u64,
    digest: String,
    event_rules: Vec<CompiledStatefulRule>,
    event_buckets: LookupBuckets,
    metric_rules: Vec<CompiledStatefulRule>,
    metric_buckets: LookupBuckets,
    log_rules: Vec<CompiledStatefulRule>,
    log_buckets: LookupBuckets,
    promotion_rules: Vec<CompiledPromotionRule>,
    promotion_buckets: LookupBuckets,
    catch_all_rules: usize,
}

fn possible_string(expected: Option<&Value>, actual: Option<&str>) -> bool {
    match expected {
        None | Some(Value::Null) => true,
        Some(Value::Array(values)) => values.iter().any(|v| possible_string(Some(v), actual)),
        Some(Value::String(value)) => actual.is_some_and(|text| {
            !value.is_ascii() || !text.is_ascii() || text.eq_ignore_ascii_case(value)
        }),
        _ => false,
    }
}

impl CompiledRuleIndex {
    pub fn may_match_metric(
        &self,
        name: &str,
        kind: &str,
        tags: &[(&str, &str)],
        fields: &[(&str, &str)],
    ) -> bool {
        self.metric_rules.iter().any(|compiled| {
            let clause = &compiled.rule.match_clause;
            is_always_true(clause)
                || (possible_string(clause.get("metric_name"), Some(name))
                    && possible_string(clause.get("metric_type"), Some(kind))
                    && fields.iter().all(|&(key, val)| {
                        possible_string(clause.get(key), (!val.is_empty()).then_some(val))
                    })
                    && clause.get("tag_equals").and_then(Value::as_object).is_none_or(|expected| {
                        expected.iter().all(|(k, v)| {
                            let actual = tags.iter().find_map(|&(key, val)| (key == k).then_some(val));
                            possible_string(Some(v), actual)
                        })
                    }))
        })
    }

    pub fn visit_simple_matches(
        &self,
        signal: &str,
        value: &str,
        mut emit: impl FnMut(&str, u64, &[String], Option<&str>),
    ) -> bool {
        let (rules, field, group) = match signal {
            "log" if self.promotion_rules.is_empty() => (&self.log_rules, "body_contains", "service_name"),
            "event" => (&self.event_rules, "body_contains", ""),
            "metric" if value.is_ascii() => (&self.metric_rules, "metric_name", "metric_name"),
            _ => return false,
        };
        for compiled in rules {
            let rule = &compiled.rule;
            if rule.match_clause.len() != 1
                || rule.match_clause.get(field).and_then(Value::as_str).is_none_or(|s| !s.is_ascii() || s.is_empty())
                || rule.group_by.len() > 1
                || rule.group_by.first().is_some_and(|key| key != group)
                || (signal == "event" && (!rule.group_by.is_empty() || compiled.anomaly_open))
                || (signal != "metric" && compiled.predicates.body_contains.is_none())
            {
                return false;
            }
        }
        for compiled in rules {
            let rule = &compiled.rule;
            let matched = if signal != "metric" {
                compiled.predicates.body_contains.as_ref().is_some_and(|p| p.is_match(value))
            } else {
                possible_string(rule.match_clause.get(field), Some(value))
            };
            if matched {
                emit(&rule.rule_id, rule.rule_revision, &compiled.read_fields, rule.group_by.first().map(String::as_str));
            }
        }
        true
    }

    pub fn may_match_log(
        &self,
        service: Option<&str>,
        body: Option<&str>,
        severity: Option<i32>,
        text: Option<&str>,
    ) -> bool {
        let possible = |clause: &Map<String, Value>, predicates: &CompiledPredicates| {
            let body = body.unwrap_or_default();
            is_always_true(clause)
                || (possible_string(clause.get("service_name"), service)
                    && possible_string(clause.get("severity_text"), text)
                    && severity.is_none_or(|n| {
                        clause.get("severity_number_min").and_then(Value::as_f64)
                            .is_none_or(|min| f64::from(n) >= min)
                        && clause.get("severity_number_max").and_then(Value::as_f64)
                            .is_none_or(|max| f64::from(n) <= max)
                    })
                    && predicates.body_contains.as_ref().is_none_or(|p| p.is_match(body))
                    && predicates.body_regex.as_ref().is_none_or(|p| p.is_match(body)))
        };
        self.log_rules.iter().any(|r| possible(&r.rule.match_clause, &r.predicates))
            || self.promotion_rules.iter().any(|r| possible(&r.rule.match_clause, &r.predicates))
    }

    /// Compiles a versioned [`RuleSetSnapshot`] into immutable lookup indexes.
    pub fn compile(snapshot: RuleSetSnapshot) -> Result<Self, IndexError> {
        let computed = snapshot.compute_digest();
        if let Some(declared) = &snapshot.digest
            && declared != &computed
        {
            return Err(IndexError::DigestMismatch {
                declared: declared.clone(),
                computed,
            });
        }

        let (event_rules, event_buckets, ev_ca) = compile_stateful_rules(snapshot.event_rules)?;
        let (metric_rules, metric_buckets, m_ca) = compile_stateful_rules(snapshot.metric_rules)?;
        let (log_rules, log_buckets, l_ca) = compile_stateful_rules(snapshot.log_rules)?;
        let (promotion_rules, promotion_buckets, p_ca) =
            compile_promotion_rules(snapshot.promotion_rules)?;

        Ok(Self {
            version: snapshot.version,
            digest: computed,
            event_rules,
            event_buckets,
            metric_rules,
            metric_buckets,
            log_rules,
            log_buckets,
            promotion_rules,
            promotion_buckets,
            catch_all_rules: ev_ca + m_ca + l_ca + p_ca,
        })
    }

    pub fn version(&self) -> u64 {
        self.version
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn stats(&self) -> IndexStats {
        IndexStats {
            version: self.version,
            event_rules: self.event_rules.len(),
            metric_rules: self.metric_rules.len(),
            log_rules: self.log_rules.len(),
            promotion_rules: self.promotion_rules.len(),
            catch_all_rules: self.catch_all_rules,
        }
    }

    /// Matches an event record against active stateful event rules.
    pub fn match_event(&self, record: &RecordView<'_>) -> Vec<CandidateMatch> {
        if self.event_rules.is_empty() {
            return Vec::new();
        }
        let mut candidate_idxs = Vec::new();
        self.event_buckets
            .collect_candidates(record, self.event_rules.len(), &mut candidate_idxs);

        let mut matches = Vec::new();
        for idx in candidate_idxs {
            let compiled = &self.event_rules[idx];
            let rule = &compiled.rule;
            let is_match = is_always_true(&rule.match_clause)
                || event_matches_with(record.raw, &rule.match_clause, Some(&compiled.predicates));
            let is_recovery = match (
                rule.match_clause.get("recovery").and_then(Value::as_object),
                compiled.recovery_predicates.as_ref(),
            ) {
                (Some(recovery), pred) => event_matches_with(record.raw, recovery, pred),
                _ => false,
            };
            let is_anomaly_candidate =
                compiled.anomaly_open && match_subject_prefix(record.subject, &rule.match_clause);

            if !(is_match || is_recovery || is_anomaly_candidate) {
                continue;
            }
            let Some((group_key, group_values)) = build_group(&rule.group_by, record.raw) else {
                continue;
            };
            matches.push(CandidateMatch {
                rule_id: rule.rule_id.clone(),
                rule_revision: rule.rule_revision,
                group_key,
                group_values,
                metric_violation_increment: None,
                metric_condition_details: None,
                recovery_match: is_recovery,
                requires_seasonal_disposition: compiled.anomaly_open,
                rule_read_fields: Arc::clone(&compiled.read_fields),
            });
        }
        matches
    }

    /// Matches a metric record against active stateful metric rules.
    pub fn match_metric(&self, record: &RecordView<'_>) -> Vec<CandidateMatch> {
        if self.metric_rules.is_empty() {
            return Vec::new();
        }
        let mut candidate_idxs = Vec::new();
        self.metric_buckets.collect_candidates(
            record,
            self.metric_rules.len(),
            &mut candidate_idxs,
        );

        let mut matches = Vec::new();
        for idx in candidate_idxs {
            let compiled = &self.metric_rules[idx];
            let rule = &compiled.rule;
            let is_match = is_always_true(&rule.match_clause)
                || metric_matches_with(record.raw, &rule.match_clause, Some(&compiled.predicates));
            if !is_match {
                continue;
            }
            let Some((group_key, group_values)) = build_group(&rule.group_by, record.raw) else {
                continue;
            };
            let (violated, details) = metric_condition_result(record.raw, &rule.match_clause);
            matches.push(CandidateMatch {
                rule_id: rule.rule_id.clone(),
                rule_revision: rule.rule_revision,
                group_key,
                group_values,
                metric_violation_increment: Some(u32::from(violated)),
                metric_condition_details: if details.is_empty() {
                    None
                } else {
                    Some(details)
                },
                recovery_match: false,
                requires_seasonal_disposition: false,
                rule_read_fields: Arc::clone(&compiled.read_fields),
            });
        }
        matches
    }

    /// Matches a log record against both active stateful log rules and log promotion rules.
    ///
    /// For promotions, `LogPromotion.match_rules/2` selects the first matching rule in
    /// `(priority asc, snapshot order)` order.
    pub fn match_log(&self, record: &RecordView<'_>) -> LogMatchOutput {
        let mut output = LogMatchOutput::default();

        if !self.log_rules.is_empty() {
            let mut candidate_idxs = Vec::new();
            self.log_buckets
                .collect_candidates(record, self.log_rules.len(), &mut candidate_idxs);
            for idx in candidate_idxs {
                let compiled = &self.log_rules[idx];
                let rule = &compiled.rule;
                let is_match = is_always_true(&rule.match_clause)
                    || log_matches_with(record.raw, &rule.match_clause, Some(&compiled.predicates));
                if !is_match {
                    continue;
                }
                let Some((group_key, group_values)) = build_group(&rule.group_by, record.raw)
                else {
                    continue;
                };
                output.candidates.push(CandidateMatch {
                    rule_id: rule.rule_id.clone(),
                    rule_revision: rule.rule_revision,
                    group_key,
                    group_values,
                    metric_violation_increment: None,
                    metric_condition_details: None,
                    recovery_match: false,
                    requires_seasonal_disposition: false,
                    rule_read_fields: Arc::clone(&compiled.read_fields),
                });
            }
        }

        if !self.promotion_rules.is_empty() {
            let mut candidate_idxs = Vec::new();
            self.promotion_buckets.collect_candidates(
                record,
                self.promotion_rules.len(),
                &mut candidate_idxs,
            );
            for idx in candidate_idxs {
                let compiled = &self.promotion_rules[idx];
                let rule = &compiled.rule;
                let is_match = is_always_true(&rule.match_clause)
                    || promotion_match_clause_matches_with(
                        record.raw,
                        &rule.match_clause,
                        Some(&compiled.predicates),
                    );
                if !is_match {
                    continue;
                }
                let severity_id = resolve_promotion_severity(record.raw, &rule.event);
                let (should_alert, alert_config) =
                    should_create_promotion_alert(&rule.event, severity_id);
                output.promotions.push(PromotionMatch {
                    rule_id: rule.rule_id.clone(),
                    rule_revision: rule.rule_revision,
                    rule_name: rule.name.clone(),
                    priority: rule.priority,
                    event_overrides: rule.event.clone(),
                    should_create_promotion_alert: should_alert,
                    alert_config,
                    resolved_severity_id: severity_id,
                    rule_read_fields: Arc::clone(&compiled.read_fields),
                });
                // Match LogPromotion's Enum.find first-match semantics.
                break;
            }
        }

        output
    }
}

fn compile_stateful_rules(
    rules: Vec<StatefulRule>,
) -> Result<(Vec<CompiledStatefulRule>, LookupBuckets, usize), IndexError> {
    let mut active: Vec<(usize, StatefulRule)> = rules
        .into_iter()
        .enumerate()
        .filter(|(_, r)| r.enabled)
        .collect();
    active.sort_by_key(|(orig, r)| (r.priority, *orig));

    let mut compiled = Vec::with_capacity(active.len());
    let mut buckets = LookupBuckets::default();
    let mut catch_all_count = 0;

    for (idx, (_, rule)) in active.into_iter().enumerate() {
        let predicates = CompiledPredicates::compile(&rule.rule_id, &rule.match_clause)?;
        let recovery_predicates = match rule.match_clause.get("recovery").and_then(Value::as_object)
        {
            Some(recovery) => Some(CompiledPredicates::compile(&rule.rule_id, recovery)?),
            None => None,
        };
        let anomaly_open = anomaly_open_rule(&rule);
        let read_fields: Arc<[String]> =
            collect_read_fields(&rule.match_clause, &rule.group_by, &rule.event, &rule.alert)
                .into();

        let mut in_catch_all = buckets.index_clause(&rule.match_clause, Some(rule.signal), idx);
        if let Some(recovery) = rule.match_clause.get("recovery").and_then(Value::as_object)
            && buckets.index_clause(recovery, Some(rule.signal), idx)
        {
            in_catch_all = true;
        }
        if anomaly_open
            && let Some(prefix) = rule
                .match_clause
                .get("subject_prefix")
                .and_then(Value::as_str)
        {
            buckets.subject_trie.insert_prefix(prefix, idx);
        }
        if in_catch_all {
            catch_all_count += 1;
        }

        compiled.push(CompiledStatefulRule {
            rule,
            predicates,
            recovery_predicates,
            anomaly_open,
            read_fields,
        });
    }

    buckets.finalize();
    Ok((compiled, buckets, catch_all_count))
}

fn compile_promotion_rules(
    rules: Vec<PromotionRule>,
) -> Result<(Vec<CompiledPromotionRule>, LookupBuckets, usize), IndexError> {
    let mut active: Vec<(usize, PromotionRule)> = rules
        .into_iter()
        .enumerate()
        .filter(|(_, r)| r.enabled)
        .collect();
    active.sort_by_key(|(orig, r)| (r.priority, *orig));

    let mut compiled = Vec::with_capacity(active.len());
    let mut buckets = LookupBuckets::default();
    let mut catch_all_count = 0;

    for (idx, (_, rule)) in active.into_iter().enumerate() {
        let predicates = CompiledPredicates::compile(&rule.rule_id, &rule.match_clause)?;
        let read_fields: Arc<[String]> =
            collect_read_fields(&rule.match_clause, &[], &rule.event, &Map::new()).into();
        if buckets.index_clause(&rule.match_clause, None, idx) {
            catch_all_count += 1;
        }
        compiled.push(CompiledPromotionRule {
            rule,
            predicates,
            read_fields,
        });
    }

    buckets.finalize();
    Ok((compiled, buckets, catch_all_count))
}

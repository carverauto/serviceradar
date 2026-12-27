use super::*;
use crate::Node;

impl CompiledStatefulRule {
    pub(super) fn event_admission(&self, record: &RecordView<'_>) -> Option<bool> {
        let recovery = self.recovers(record.raw);
        (recovery
            || (self.anomaly_open && match_subject_prefix(record.subject, &self.rule.match_clause))
            || self.matches(Signal::Event, record.raw))
        .then_some(recovery)
    }

    fn recovers(&self, raw: Node<'_>) -> bool {
        self.rule
            .match_clause
            .get("recovery")
            .and_then(Value::as_object)
            .is_some_and(|clause| {
                event_matches_with(raw, clause, self.recovery_predicates.as_ref())
            })
    }

    pub(super) fn matches(&self, signal: Signal, raw: Node<'_>) -> bool {
        let clause = &self.rule.match_clause;
        let predicates = Some(&self.predicates);
        is_always_true(clause)
            || match signal {
                Signal::Event => event_matches_with(raw, clause, predicates),
                Signal::Log => log_matches_with(raw, clause, predicates),
                Signal::Metric => metric_matches(raw, clause),
            }
    }
}

impl CompiledPromotionRule {
    pub(super) fn matches(&self, raw: Node<'_>) -> bool {
        is_always_true(&self.rule.match_clause)
            || promotion_match_clause_matches_with(
                raw,
                &self.rule.match_clause,
                Some(&self.predicates),
            )
    }
}

impl CompiledRuleIndex {
    pub fn borrowed_promotion(
        &self,
        record: &RecordView<'_>,
        scratch: &mut Vec<usize>,
    ) -> Option<&PromotionRule> {
        self.promotion_buckets
            .collect_candidates(record, self.promotion_rules.len(), scratch);
        for &idx in scratch.iter() {
            let compiled = &self.promotion_rules[idx];
            if compiled.matches(record.raw) {
                return Some(&compiled.rule);
            }
        }
        None
    }

    pub fn visit_matches(
        &self,
        signal: Signal,
        record: &RecordView<'_>,
        scratch: &mut Vec<usize>,
        mut emit: impl for<'k, 'v> FnMut(
            &str,
            u64,
            &crate::ReadFields,
            &mut dyn Iterator<Item = (&'k str, crate::GroupValue<'v>)>,
            bool,
            bool,
        ),
    ) -> bool {
        if signal == Signal::Event && record.engine_generated() {
            scratch.clear();
            return true;
        }
        let (rules, buckets) = match signal {
            Signal::Log => (&self.log_rules, &self.log_buckets),
            Signal::Event => (&self.event_rules, &self.event_buckets),
            Signal::Metric => (&self.metric_rules, &self.metric_buckets),
        };
        let value = |key: &str| record.borrowed_group_value(key);
        buckets.collect_candidates(record, rules.len(), scratch);
        if signal == Signal::Event
            && scratch.iter().any(|&idx| {
                let compiled = &rules[idx];
                compiled.anomaly_open
                    && compiled.event_admission(record).is_some()
                    && compiled
                        .rule
                        .group_by
                        .iter()
                        .all(|key| value(key).is_some())
            })
        {
            return false;
        }
        for &idx in scratch.iter() {
            let compiled = &rules[idx];
            if compiled.anomaly_open {
                continue;
            }
            let recovery = signal == Signal::Event && compiled.recovers(record.raw);
            if recovery || compiled.matches(signal, record.raw) {
                let rule = &compiled.rule;
                if rule.group_by.iter().any(|k| value(k).is_none()) {
                    continue;
                }
                let violated = signal == Signal::Metric
                    && crate::matcher::metric::evaluate_condition(
                        record.raw,
                        &rule.match_clause,
                        false,
                    )
                    .0;
                let mut group = rule
                    .group_by
                    .iter()
                    .map(|k| (k.as_str(), value(k).unwrap()));
                emit(
                    &rule.rule_id,
                    rule.rule_revision,
                    &compiled.read_fields,
                    &mut group,
                    violated,
                    recovery,
                );
            }
        }
        true
    }
}

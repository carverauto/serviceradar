use super::*;

impl CompiledStatefulRule {
    pub(super) fn recovers(&self, raw: &Value) -> bool {
        self.rule.match_clause.get("recovery").and_then(Value::as_object)
            .is_some_and(|clause| event_matches_with(raw, clause, self.recovery_predicates.as_ref()))
    }

    pub(super) fn matches(&self, signal: Signal, raw: &Value) -> bool {
        let clause = &self.rule.match_clause;
        let predicates = Some(&self.predicates);
        is_always_true(clause) || match signal {
            Signal::Event => event_matches_with(raw, clause, predicates),
            Signal::Log => log_matches_with(raw, clause, predicates),
            Signal::Metric => metric_matches_with(raw, clause, predicates),
        }
    }
}

impl CompiledPromotionRule {
    pub(super) fn matches(&self, raw: &Value) -> bool {
        is_always_true(&self.rule.match_clause)
            || promotion_match_clause_matches_with(raw, &self.rule.match_clause, Some(&self.predicates))
    }
}

impl CompiledRuleIndex {
    pub fn borrowed_promotion(&self, record: &RecordView<'_>, scratch: &mut Vec<usize>)
        -> Option<Option<&PromotionMatch>>
    {
        self.promotion_buckets.collect_candidates(record, self.promotion_rules.len(), scratch);
        for &idx in scratch.iter() {
            let compiled = &self.promotion_rules[idx];
            if compiled.matches(record.raw) {
                return compiled.prepared.as_ref().map(Some);
            }
        }
        Some(None)
    }

    pub fn visit_matches(
        &self, signal: Signal, record: &RecordView<'_>, scratch: &mut Vec<usize>,
        mut emit: impl for<'k, 'v> FnMut(&str, u64, &[String], &mut dyn Iterator<Item = (&'k str, &'v str)>, bool, bool),
    ) -> bool {
        let (rules, buckets) = match signal {
            Signal::Log => (&self.log_rules, &self.log_buckets),
            Signal::Event => (&self.event_rules, &self.event_buckets),
            Signal::Metric => (&self.metric_rules, &self.metric_buckets),
        };
        let value = |key: &str| {
            crate::matcher::group_scalar(record.raw, key).or_else(|| match (signal, key) {
                (Signal::Log, "service_name") | (Signal::Metric, "metric_name" | "device_id") => record.raw.get(key),
                _ => None,
            }).and_then(Value::as_str)
        };
        buckets.collect_candidates(record, rules.len(), scratch);
        if scratch.iter().any(|&idx| {
            let r = &rules[idx];
            r.rule.group_by.iter().any(|k| value(k).is_none())
                || (signal == Signal::Event && r.anomaly_open)
        }) {
            return false;
        }
        for &idx in scratch.iter() {
            let compiled = &rules[idx];
            let recovery = signal == Signal::Event && compiled.recovers(record.raw);
            if recovery || compiled.matches(signal, record.raw) {
                let rule = &compiled.rule;
                let violated = signal == Signal::Metric &&
                    crate::matcher::metric::evaluate_condition(record.raw, &rule.match_clause, false).0;
                let mut group = rule.group_by.iter().map(|k| (k.as_str(), value(k).unwrap()));
                emit(&rule.rule_id, rule.rule_revision, &compiled.read_fields, &mut group, violated, recovery);
            }
        }
        true
    }
}

use super::*;

impl CompiledStatefulRule {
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
        mut emit: impl FnMut(&str, u64, &[String], Option<&str>, bool),
    ) -> bool {
        let (rules, buckets, group) = match signal {
            Signal::Log => (&self.log_rules, &self.log_buckets, Some("service_name")),
            Signal::Event => (&self.event_rules, &self.event_buckets, None),
            Signal::Metric => (&self.metric_rules, &self.metric_buckets, Some("metric_name")),
        };
        buckets.collect_candidates(record, rules.len(), scratch);
        if scratch.iter().any(|&idx| {
            let r = &rules[idx];
            r.rule.group_by.len() > 1
                || r.rule.group_by.first().is_some_and(|k| Some(k.as_str()) != group)
                || (signal == Signal::Event && (r.anomaly_open || r.rule.match_clause.contains_key("recovery")))
        }) {
            return false;
        }
        for &idx in scratch.iter() {
            let compiled = &rules[idx];
            if compiled.matches(signal, record.raw) {
                let rule = &compiled.rule;
                let violated = signal == Signal::Metric &&
                    crate::matcher::metric::evaluate_condition(record.raw, &rule.match_clause, false).0;
                emit(&rule.rule_id, rule.rule_revision, &compiled.read_fields,
                    rule.group_by.first().map(String::as_str), violated);
            }
        }
        true
    }
}

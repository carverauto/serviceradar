use super::*;
use crate::matcher::metric::compare_metric_value;

fn equals(expected: &Value, actual: Option<&str>) -> Option<bool> {
    match expected {
        Value::String(s) if s.is_ascii() && actual.is_none_or(str::is_ascii) =>
            Some(actual.is_some_and(|a| a.eq_ignore_ascii_case(s))),
        Value::Array(values) => values.iter().try_fold(false, |found, v| Some(found || equals(v, actual)?)),
        _ => None,
    }
}

fn text_match(
    clause: &Map<String, Value>, predicates: &CompiledPredicates,
    body: &str, service: Option<&str>, subject: Option<&str>,
) -> Option<bool> {
    let mut matched = !clause.is_empty();
    for (key, expected) in clause {
        matched &= match key.as_str() {
            "service_name" => equals(expected, service)?,
            "subject_prefix" => match_subject_prefix(subject, clause),
            "body_contains" => predicates.body_contains.as_ref()?.is_match(body),
            _ => return None,
        };
    }
    Some(matched)
}

impl CompiledRuleIndex {
    pub fn borrowed_promotion(&self, body: &str, service: Option<&str>, subject: &str)
        -> Option<Option<&PromotionMatch>> {
        for r in &self.promotion_rules {
            if text_match(&r.rule.match_clause, &r.predicates, body, service, Some(subject))? {
                return r.prepared.as_ref().map(Some);
            }
        }
        Some(None)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn visit_borrowed_matches(
        &self, signal: &str, value: &str, service: Option<&str>, subject: Option<&str>,
        number: f64, metadata: &[(&str, &str)], tags: &[(&str, &str)],
        mut emit: impl FnMut(&str, u64, &[String], Option<&str>, bool),
    ) -> bool {
        let (rules, group) = match signal {
            "log" => (&self.log_rules, "service_name"),
            "event" => (&self.event_rules, ""),
            "metric" => (&self.metric_rules, "metric_name"),
            _ => return false,
        };
        let evaluate = |r: &CompiledStatefulRule| -> Option<(bool,bool)> {
            let rule = &r.rule;
            if rule.group_by.len() > 1 || rule.group_by.first().is_some_and(|key| key != group)
                || (signal == "event" && (!rule.group_by.is_empty() || r.anomaly_open)) {
                return None;
            }
            let clause = &rule.match_clause;
            if signal != "metric" {
                return Some((text_match(clause, &r.predicates, value, service, subject)?, false));
            }
            let mut matched = !clause.is_empty();
            let mut violated = true;
            for (key, v) in clause {
                match key.as_str() {
                    "metric_name" => matched &= equals(v, Some(value))?,
                    "metadata_equals" | "tag_equals" => {
                        let map = if key == "tag_equals" { tags } else { metadata };
                        for (k, expected) in v.as_object()? {
                            let actual = map.iter().find_map(|&(name, s)| (name == k).then_some(s))?;
                            matched &= equals(expected, Some(actual))?;
                        }
                    }
                    "condition" | "metric_condition" | "threshold_condition" => {
                        let threshold = v.get("threshold")?.as_f64()?;
                        let op = v.get("comparison").and_then(Value::as_str).unwrap_or("gt");
                        if op.bytes().any(|b| b.is_ascii_uppercase()) { return None; }
                        violated = compare_metric_value(Some(number), Some(threshold), op);
                    }
                    _ => return None,
                }
            }
            Some((matched, violated))
        };
        if rules.iter().any(|r| evaluate(r).is_none()) { return false; }
        for r in rules {
            if let Some((true, violated)) = evaluate(r) {
                emit(&r.rule.rule_id, r.rule.rule_revision, &r.read_fields,
                    r.rule.group_by.first().map(String::as_str), violated);
            }
        }
        true
    }
}

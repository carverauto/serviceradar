//! Cheap pre-evaluation guards for Zen rules.
//!
//! A [`RuleGuard`] is evaluated directly against the record before invoking
//! `zen-engine`. If the guard returns `false`, the rule is skipped without
//! cloning the record or allocating a Zen context.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use zen_engine::Variable;

/// A cheap predicate that must hold before a rule is evaluated.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum RuleGuard {
    /// Passes when the dotted field path exists and is not `null`.
    Exists { field: String },
    /// Passes when the dotted field path equals `value`.
    Equals { field: String, value: Value },
    /// Passes when the dotted field path is a string starting with `prefix`.
    Prefix { field: String, prefix: String },
    /// Passes when the dotted field path is a string containing `needle`.
    Contains { field: String, needle: String },
    /// Passes when the dotted field path is a JSON number.
    IsNumber { field: String },
    /// Passes when at least one child guard passes.
    AnyOf { guards: Vec<RuleGuard> },
    /// Passes when every child guard passes.
    AllOf { guards: Vec<RuleGuard> },
}

impl RuleGuard {
    /// Evaluates the guard against a `serde_json::Value`.
    pub fn matches_value(&self, record: &Value) -> bool {
        match self {
            Self::Exists { field } => lookup_json(record, field).is_some_and(|v| !v.is_null()),
            Self::Equals { field, value } => lookup_json(record, field) == Some(value),
            Self::Prefix { field, prefix } => lookup_json(record, field)
                .and_then(Value::as_str)
                .is_some_and(|s| s.starts_with(prefix.as_str())),
            Self::Contains { field, needle } => lookup_json(record, field)
                .and_then(Value::as_str)
                .is_some_and(|s| s.contains(needle.as_str())),
            Self::IsNumber { field } => lookup_json(record, field).is_some_and(Value::is_number),
            Self::AnyOf { guards } => guards.iter().any(|g| g.matches_value(record)),
            Self::AllOf { guards } => guards.iter().all(|g| g.matches_value(record)),
        }
    }

    /// Evaluates the guard against a Zen [`Variable`] without converting it to JSON.
    pub fn matches_variable(&self, record: &Variable) -> bool {
        match self {
            Self::Exists { field } => {
                lookup_var(record, field).is_some_and(|v| !matches!(v, Variable::Null))
            }
            Self::Equals { field, value } => {
                lookup_var(record, field).is_some_and(|v| v.to_value() == *value)
            }
            Self::Prefix { field, prefix } => lookup_var(record, field)
                .is_some_and(|v| v.as_str().is_some_and(|s| s.starts_with(prefix.as_str()))),
            Self::Contains { field, needle } => lookup_var(record, field)
                .is_some_and(|v| v.as_str().is_some_and(|s| s.contains(needle.as_str()))),
            Self::IsNumber { field } => lookup_var(record, field).is_some_and(|v| match v {
                Variable::Number(_) => true,
                Variable::Dynamic(dynamic) => dynamic.type_name() == "number",
                _ => false,
            }),
            Self::AnyOf { guards } => guards.iter().any(|g| g.matches_variable(record)),
            Self::AllOf { guards } => guards.iter().all(|g| g.matches_variable(record)),
        }
    }
}

/// Extracts an optional guard embedded in a JDM rule document's metadata.
///
/// Checks top-level `"serviceradar_guard"`, top-level `"guard"`, and
/// `"metadata"."guard"`. Unknown/malformed optional guard fields return `None`
/// so a rule still runs safely through `zen-engine`.
pub(crate) fn extract_guard_from_jdm(raw_json: &Value) -> Option<RuleGuard> {
    let obj = raw_json.as_object()?;
    let candidate = obj
        .get("serviceradar_guard")
        .or_else(|| obj.get("guard"))
        .or_else(|| {
            obj.get("metadata")
                .and_then(Value::as_object)
                .and_then(|m| m.get("guard"))
        })?;
    serde_json::from_value(candidate.clone()).ok()
}

/// Resolves a field path from a JSON object (direct key first, then dotted segments).
pub(crate) fn lookup_json<'a>(record: &'a Value, path: &str) -> Option<&'a Value> {
    let obj = record.as_object()?;
    if let Some(direct) = obj.get(path) {
        return Some(direct);
    }
    let mut cur = record;
    for segment in path.split('.') {
        cur = cur.as_object()?.get(segment)?;
    }
    Some(cur)
}

/// Resolves a field path from a Zen `Variable` object (direct key first, then dotted segments).
pub(crate) fn lookup_var(record: &Variable, path: &str) -> Option<Variable> {
    let Variable::Object(fields) = record else {
        return None;
    };
    if let Some(direct) = fields.borrow().get(&Variable::key(path)) {
        return Some(direct.shallow_clone());
    }
    let mut cur = record.shallow_clone();
    for segment in path.split('.') {
        let next = match &cur {
            Variable::Object(map) => map
                .borrow()
                .get(&Variable::key(segment))
                .map(Variable::shallow_clone),
            _ => None,
        }?;
        cur = next;
    }
    Some(cur)
}

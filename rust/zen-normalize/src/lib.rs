//! Ordered Zen rule normalization shared by collectors and the core NIF.
//!
//! A [`RuleSet`] is compiled once from ordered `(key, JDM JSON)` pairs and then
//! applied to many records. Each rule sees the record as the previous rules
//! left it, and its result is laid over that record:
//!
//! - an object result merges into an object record key by key, recursively;
//! - an explicit `null` replaces the field and stays present;
//! - arrays and scalars replace the field;
//! - a field the result does not mention is kept.
//!
//! This is not Zen's built-in merge, which treats `null` differently.
//!
//! Zen deletes a top-level `null` from a rule's own result, so a rule cannot
//! remove a field by nulling it: the result no longer mentions the field and
//! the record keeps it. A rule removes top-level fields by returning their
//! names as an array of strings in [`REMOVE_FIELDS`]. That field is an
//! instruction, never data: it is not written to the record, and a record
//! that arrives carrying it does not show it to the rules, so a sender cannot
//! remove fields by naming them in a log.
//!
//! Records stay [`Variable`] values between rules; strings are shared, not
//! copied. A record is JSON text only at [`RuleSet::normalize_json`], once on
//! the way in and once on the way out. A collector that decoded the record
//! itself builds the [`Variable`] directly, with [`number`] and [`float`] for
//! its numbers, and calls [`RuleSet::normalize`]. A caller holding a
//! [`serde_json::Value`] mutates it directly via [`RuleSet::normalize_value`].
//!
//! At compile time, each rule is classified as:
//! - [`RuleExecutionKind::Passthrough`]: pure identity graph, skipped at zero cost;
//! - [`RuleExecutionKind::NativeFastPath`]: bundled rule whose canonical SHA-256
//!   digest matches the pinned template verbatim; any edit falls back to `zen-engine`;
//! - [`RuleExecutionKind::ZenEngine`]: evaluated via `zen-engine`.
//!
//! Rules may also carry a [`RuleGuard`] (explicit, embedded in JDM metadata, or
//! inferred for bundled rules) so non-matching records skip evaluation in nanoseconds.
//!
//! Zen stores numbers as 96-bit decimals, so a number a rule returns comes back
//! in Zen's normal form (`1.0` becomes `1`). A JSON number no rule returns
//! keeps its original text, including one a decimal cannot hold, such as
//! `1e300`; rules see that one as `null`.

use std::any::Any;
use std::fmt;
use std::rc::Rc;
use std::sync::Arc;
use zen_engine::DecisionEngine;
use zen_engine::loader::MemoryLoader;
use zen_engine::model::DecisionContent;
use zen_engine::nodes::custom::NoopCustomNode;

use zen_expression::variable::DynamicVariable;

mod activation;
mod bundle;
mod fast_paths;
mod guard;

pub use activation::{ActiveRules, Offer, RulesStatus};
pub use bundle::{BUNDLE_SCHEMA, BundleError, RuleBundle};
pub use fast_paths::{
    DIGEST_CEF_SEVERITY, DIGEST_CORAZA_WAF, DIGEST_FALCO_NORMALIZE, DIGEST_NETFLOW_TO_OCSF,
    DIGEST_STRIP_FULL_MESSAGE, DIGEST_SYSLOG_SEVERITY, NativeFastPath, canonical_jdm_digest,
};
pub use guard::RuleGuard;
pub use zen_engine::Variable;

/// The result field in which a rule names the top-level fields to remove.
pub const REMOVE_FIELDS: &str = "serviceradar_remove_fields";

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("invalid Zen rule {key}: {reason}")]
    InvalidRule { key: String, reason: String },
    #[error("failed to evaluate Zen rule {key}: {reason}")]
    Evaluation { key: String, reason: String },
    #[error("invalid context JSON: {0}")]
    InvalidContext(serde_json::Error),
    #[error("failed to encode normalized JSON: {0}")]
    Encode(serde_json::Error),
}

/// How a compiled rule executes at runtime.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleExecutionKind {
    /// Pure `inputNode -> outputNode` identity graph; skipped at zero cost.
    Passthrough,
    /// Digest-verified native implementation for a bundled pure field-mapping rule.
    NativeFastPath(NativeFastPath),
    /// Standard `zen-engine` evaluation.
    ZenEngine,
}

/// Diagnostic metadata for a compiled rule's execution plan.
#[derive(Debug, Clone, PartialEq)]
pub struct RulePlanInfo {
    pub key: String,
    pub digest: String,
    pub kind: RuleExecutionKind,
    pub guard: Option<RuleGuard>,
}

struct CompiledRule {
    key: String,
    digest: String,
    kind: RuleExecutionKind,
    guard: Option<RuleGuard>,
}

/// Ordered rules, parsed and compiled ahead of the records they normalize.
#[derive(Clone)]
pub struct RuleSet {
    engine: DecisionEngine,
    rules: Arc<[CompiledRule]>,
}

impl RuleSet {
    /// Parses every rule and compiles the set. A rule that parses but cannot be
    /// compiled is still accepted here and reports its error when evaluated,
    /// which is where an uncompiled rule reports it.
    pub fn compile<K, R>(rules: &[(K, R)]) -> Result<Self, Error>
    where
        K: AsRef<str>,
        R: AsRef<str>,
    {
        let with_guards: Vec<(&str, &str, Option<RuleGuard>)> = rules
            .iter()
            .map(|(k, r)| (k.as_ref(), r.as_ref(), None))
            .collect();
        Self::compile_with_guards(&with_guards)
    }

    /// Like [`RuleSet::compile`], with optional explicit [`RuleGuard`] overrides
    /// supplied by a manifest or caller.
    pub fn compile_with_guards<K, R>(rules: &[(K, R, Option<RuleGuard>)]) -> Result<Self, Error>
    where
        K: AsRef<str>,
        R: AsRef<str>,
    {
        let loader = MemoryLoader::default();
        let mut compiled = Vec::with_capacity(rules.len());
        let mut needs_engine = false;

        for (key, rule_json, explicit_guard) in rules {
            let key = key.as_ref();
            let raw_text = rule_json.as_ref();

            let content: DecisionContent =
                serde_json::from_str(raw_text).map_err(|error| Error::InvalidRule {
                    key: key.to_owned(),
                    reason: error.to_string(),
                })?;

            let raw_value: serde_json::Value =
                serde_json::from_str(raw_text).map_err(|error| Error::InvalidRule {
                    key: key.to_owned(),
                    reason: error.to_string(),
                })?;
            let digest = canonical_jdm_digest(&raw_value);

            let kind = if fast_paths::is_passthrough_jdm(&raw_value) {
                RuleExecutionKind::Passthrough
            } else if let Some(fp) = NativeFastPath::from_digest(&digest) {
                RuleExecutionKind::NativeFastPath(fp)
            } else {
                RuleExecutionKind::ZenEngine
            };

            let guard = explicit_guard
                .clone()
                .or_else(|| guard::extract_guard_from_jdm(&raw_value))
                .or_else(|| fast_paths::infer_bundled_guard(&digest));

            // Still register non-passthrough rules in the engine so native fast
            // paths can fall back cleanly on exotic input shapes.
            if kind != RuleExecutionKind::Passthrough {
                loader.add(key, content);
                needs_engine = true;
            }

            compiled.push(CompiledRule {
                key: key.to_owned(),
                digest,
                kind,
                guard,
            });
        }

        let engine = DecisionEngine::new(Arc::new(loader), Arc::new(NoopCustomNode));
        if needs_engine {
            engine.compile();
        }
        Ok(Self {
            engine,
            rules: compiled.into(),
        })
    }

    pub fn is_empty(&self) -> bool {
        self.rules.is_empty()
    }

    /// Returns the execution plan chosen for each rule in evaluation order.
    pub fn plan(&self) -> Vec<RulePlanInfo> {
        self.rules
            .iter()
            .map(|r| RulePlanInfo {
                key: r.key.clone(),
                digest: r.digest.clone(),
                kind: r.kind,
                guard: r.guard.clone(),
            })
            .collect()
    }

    /// Applies every rule in order and returns the normalized record.
    pub fn normalize(&self, record: Variable) -> Result<Variable, Error> {
        let mut record = record;
        for rule in self.rules.iter() {
            if rule.kind == RuleExecutionKind::Passthrough {
                continue;
            }
            if let Some(guard) = &rule.guard
                && !guard.matches_variable(&record)
            {
                continue;
            }
            if let RuleExecutionKind::NativeFastPath(fp) = rule.kind {
                let mut value = record.to_value();
                if fp.apply_value(&mut value) {
                    record = record_from_json(value);
                    continue;
                }
            }
            record = self.eval_zen_rule(&rule.key, record)?;
        }
        Ok(record)
    }

    /// Applies every rule in order directly to a mutable [`serde_json::Value`],
    /// avoiding JSON text serialize/deserialize round-trips.
    pub fn normalize_value(&self, value: &mut serde_json::Value) -> Result<(), Error> {
        for rule in self.rules.iter() {
            if rule.kind == RuleExecutionKind::Passthrough {
                continue;
            }
            if let Some(guard) = &rule.guard
                && !guard.matches_value(value)
            {
                continue;
            }
            if let RuleExecutionKind::NativeFastPath(fp) = rule.kind
                && fp.apply_value(value)
            {
                continue;
            }
            let input = record_from_json(std::mem::take(value));
            let output = self.eval_zen_rule(&rule.key, input)?;
            *value = output.to_value();
        }
        Ok(())
    }

    fn eval_zen_rule(&self, key: &str, record: Variable) -> Result<Variable, Error> {
        let evaluation = |reason: String| Error::Evaluation {
            key: key.to_owned(),
            reason,
        };
        let result = futures::executor::block_on(self.engine.evaluate(key, rule_context(&record)))
            .map_err(|error| evaluation(error.to_string()))?
            .result;
        let removed = take_removed_fields(&result).map_err(evaluation)?;
        let record = overlay(record, result);
        if let Variable::Object(fields) = &record {
            let mut fields = fields.borrow_mut();
            for field in &removed {
                fields.remove_str(field);
            }
        }
        Ok(record)
    }

    /// [`RuleSet::normalize`] for a caller that holds JSON text. An empty rule
    /// set returns the record without converting its numbers.
    pub fn normalize_json(&self, record_json: &str) -> Result<String, Error> {
        let record: serde_json::Value =
            serde_json::from_str(record_json).map_err(Error::InvalidContext)?;
        let normalized = if self.is_empty() {
            record
        } else {
            self.normalize(record_from_json(record))?.to_value()
        };
        serde_json::to_string(&normalized).map_err(Error::Encode)
    }
}

/// A number from a JSON record, kept as written until a rule result replaces
/// it. Rules evaluate its decimal value instead.
struct JsonNumber(serde_json::Number);

impl JsonNumber {
    /// `null` when Zen's decimal cannot hold the number.
    fn for_rule(&self) -> Variable {
        Variable::from(serde_json::Value::Number(self.0.clone()))
    }
}

impl fmt::Display for JsonNumber {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

impl DynamicVariable for JsonNumber {
    fn type_name(&self) -> &'static str {
        "number"
    }

    fn as_any(&self) -> &dyn Any {
        self
    }

    fn to_value(&self) -> serde_json::Value {
        serde_json::Value::Number(self.0.clone())
    }
}

/// A number for a record built without JSON text. Like a number parsed from a
/// JSON record, it keeps this exact value until a rule result replaces it.
pub fn number(number: impl Into<serde_json::Number>) -> Variable {
    Variable::Dynamic(Rc::new(JsonNumber(number.into())))
}

/// [`number`] for a float. JSON has no NaN or infinity, so those are `null`,
/// which is what encoding them as JSON text produces.
pub fn float(value: f64) -> Variable {
    serde_json::Number::from_f64(value).map_or(Variable::Null, number)
}

fn record_from_json(value: serde_json::Value) -> Variable {
    use serde_json::Value;
    match value {
        Value::Number(value) => number(value),
        Value::Array(items) => {
            Variable::from_array(items.into_iter().map(record_from_json).collect())
        }
        Value::Object(fields) => Variable::from_object(
            fields
                .into_iter()
                .map(|(key, value)| (Variable::key(&key), record_from_json(value)))
                .collect(),
        ),
        scalar => Variable::from(scalar),
    }
}

/// The context one rule evaluates. A rule may write into its context, so it
/// gets its own containers and the record changes only through [`overlay`];
/// strings are still shared.
fn rule_context(record: &Variable) -> Variable {
    let context = copy_for_rule(record);
    if let Variable::Object(fields) = &context {
        fields.borrow_mut().remove_str(REMOVE_FIELDS);
    }
    context
}

fn copy_for_rule(record: &Variable) -> Variable {
    match record {
        Variable::Array(items) => {
            Variable::from_array(items.borrow().iter().map(copy_for_rule).collect())
        }
        Variable::Object(fields) => Variable::from_object(
            fields
                .borrow()
                .iter()
                .map(|(key, value)| (key.clone(), copy_for_rule(value)))
                .collect(),
        ),
        Variable::Dynamic(value) => match value.as_any().downcast_ref::<JsonNumber>() {
            Some(number) => number.for_rule(),
            None => record.shallow_clone(),
        },
        other => other.shallow_clone(),
    }
}

/// Takes the removal instruction out of a rule result, so it is acted on and
/// never stored.
fn take_removed_fields(result: &Variable) -> Result<Vec<String>, String> {
    let Variable::Object(fields) = result else {
        return Ok(Vec::new());
    };
    let Some(instruction) = fields.borrow_mut().remove_str(REMOVE_FIELDS) else {
        return Ok(Vec::new());
    };
    let names = match &instruction {
        Variable::Array(names) => names
            .borrow()
            .iter()
            .map(|name| name.as_str().map(str::to_owned))
            .collect::<Option<Vec<_>>>(),
        _ => None,
    };
    names.ok_or_else(|| format!("{REMOVE_FIELDS} must be an array of field names"))
}

/// Lays a rule result over the record it was computed from.
///
/// Containers taken from the result are copied, so a result that names one
/// object under two fields cannot make a later overlay change both.
fn overlay(record: Variable, result: Variable) -> Variable {
    match (record, result) {
        (Variable::Object(fields), Variable::Object(changes)) => {
            for (key, change) in changes.borrow().iter() {
                let existing = fields.borrow().get(key).map(Variable::shallow_clone);
                let merged = match existing {
                    Some(existing) => overlay(existing, change.shallow_clone()),
                    None => change.deep_clone(),
                };
                fields.borrow_mut().insert(key.clone(), merged);
            }
            Variable::Object(fields)
        }
        (_, result) => result.deep_clone(),
    }
}

#[cfg(test)]
mod tests;
#[cfg(test)]
mod tests_fast_paths;
#[cfg(test)]
mod tests_guards;

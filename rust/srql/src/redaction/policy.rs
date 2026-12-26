use super::keys::{KeyMatcher, normalize_key};
use super::text::redact_text_with_replacement;
use super::{DEFAULT_REDACTION_REPLACEMENT, is_telemetry_entity};
use crate::parser::Entity;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::borrow::Cow;

fn default_true() -> bool {
    true
}

fn default_replacement() -> String {
    DEFAULT_REDACTION_REPLACEMENT.to_string()
}

/// Optional read-time redaction policy applied to telemetry entities returned by SRQL.
///
/// Disabled by default (`enabled: false`), leaving stored and returned values untouched
/// with zero allocation overhead.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RedactionPolicy {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_true")]
    pub use_builtin_patterns: bool,
    #[serde(default)]
    pub extra_attribute_keys: Vec<String>,
    #[serde(default = "default_replacement")]
    pub replacement: String,
}

impl Default for RedactionPolicy {
    fn default() -> Self {
        Self::disabled()
    }
}

impl RedactionPolicy {
    /// Returns a disabled policy (the default).
    pub fn disabled() -> Self {
        Self {
            enabled: false,
            use_builtin_patterns: true,
            extra_attribute_keys: Vec::new(),
            replacement: default_replacement(),
        }
    }

    /// Returns an enabled policy using the built-in secret patterns.
    pub fn builtin_enabled() -> Self {
        Self {
            enabled: true,
            ..Self::disabled()
        }
    }

    /// Returns an enabled policy with built-in patterns plus operator-named attribute keys.
    pub fn with_extra_keys<I, S>(keys: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            enabled: true,
            extra_attribute_keys: keys.into_iter().map(Into::into).collect(),
            ..Self::disabled()
        }
    }

    /// Deserializes a policy from an optional CNPG runtime setting JSON payload.
    ///
    /// `None` or blank input yields the disabled default policy.
    pub fn from_setting_json(raw: Option<&str>) -> serde_json::Result<Self> {
        match raw.map(str::trim) {
            None | Some("") => Ok(Self::disabled()),
            Some(json) => serde_json::from_str(json),
        }
    }

    /// Deserializes a policy from a JSON value.
    pub fn from_setting_value(value: &Value) -> serde_json::Result<Self> {
        serde_json::from_value(value.clone())
    }

    /// Redacts a single text value according to this policy.
    ///
    /// Borrows `text` without allocating when disabled or when the fast precheck
    /// proves no secret pattern can match.
    pub fn redact_text<'a>(&self, text: &'a str) -> Cow<'a, str> {
        if !self.enabled {
            return Cow::Borrowed(text);
        }
        let extras = self.normalized_extras();
        redact_text_with_replacement(text, &self.replacement, self.matcher(&extras))
    }

    /// Recursively redacts a JSON value in place when `self.enabled` is `true`.
    pub fn redact_json_in_place(&self, value: &mut Value) {
        if !self.enabled {
            return;
        }
        let extras = self.normalized_extras();
        self.redact_value_inner(value, self.matcher(&extras));
    }

    /// Redacts query result rows in place when `self.enabled` is `true` and
    /// `entity` is a telemetry entity.
    pub fn redact_results_for_entity(&self, entity: &Entity, results: &mut [Value]) {
        if !self.enabled || !is_telemetry_entity(entity) {
            return;
        }
        let extras = self.normalized_extras();
        let matcher = self.matcher(&extras);
        for row in results {
            self.redact_value_inner(row, matcher);
        }
    }

    fn normalized_extras(&self) -> Vec<String> {
        self.extra_attribute_keys
            .iter()
            .filter_map(|key| normalize_key(key))
            .collect()
    }

    fn matcher<'a>(&self, extras: &'a [String]) -> KeyMatcher<'a> {
        KeyMatcher {
            builtin: self.use_builtin_patterns,
            extras,
        }
    }

    fn redact_value_inner(&self, value: &mut Value, matcher: KeyMatcher<'_>) {
        match value {
            Value::Object(map) => {
                for (key, nested) in map.iter_mut() {
                    if is_sensitive_entry(key, nested, matcher) {
                        *nested = Value::String(self.replacement.clone());
                    } else {
                        self.redact_value_inner(nested, matcher);
                    }
                }
            }
            Value::Array(items) => {
                for item in items {
                    self.redact_value_inner(item, matcher);
                }
            }
            Value::String(text) => {
                if let Cow::Owned(redacted) =
                    redact_text_with_replacement(text, &self.replacement, matcher)
                {
                    *text = redacted;
                }
            }
            Value::Null | Value::Bool(_) | Value::Number(_) => {}
        }
    }
}

fn is_sensitive_entry(key: &str, value: &Value, matcher: KeyMatcher<'_>) -> bool {
    let Some(normalized) = normalize_key(key) else {
        return false;
    };
    if matcher.matches(&normalized) {
        return true;
    }
    matcher.builtin
        && normalized == "key"
        && value.as_str().is_some_and(|s| {
            s.chars()
                .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
        })
}

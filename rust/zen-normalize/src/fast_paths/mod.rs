//! Compile-time passthrough detection, canonical JDM digests, inferred guards,
//! and digest-gated native fast paths for bundled Zen rules.
//!
//! Each native fast path is selected **strictly** when the canonical SHA-256
//! digest of the rule document equals the pinned bundled template digest. Any
//! edited rule automatically falls back to `zen-engine`.

mod netflow;

use crate::guard::RuleGuard;
use serde_json::{Map, Number, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};

// Canonical SHA-256 digests (sorted keys, compact JSON) of the bundled rule
// templates under `elixir/serviceradar_core/priv/zen/rules/`.
pub const DIGEST_STRIP_FULL_MESSAGE: &str =
    "sha256:27382a4963c69e17542953f3c16b208fa2f60cf3e97385901aea4800eed6c2b2";
pub const DIGEST_CEF_SEVERITY: &str =
    "sha256:0164f939b943dc8c5be0775f804dcb534315db9d4a159d602dae126a17dbc16e";
pub const DIGEST_SYSLOG_SEVERITY: &str =
    "sha256:9e382b5b3523d281c80f647c94c4e71c02f35f1054595755a77f7ff2b63687e7";
pub const DIGEST_FALCO_NORMALIZE: &str =
    "sha256:33520abf194aa6158cbe8523d38b37741004b8322f1b35f62a13ab2a076bbf56";
pub const DIGEST_NETFLOW_TO_OCSF: &str =
    "sha256:0752293c8355d97dec4ece7c4ab562ca56e6cd4fe03f571e6d1dc96514fb1473";
pub const DIGEST_CORAZA_WAF: &str =
    "sha256:233c38b6d164a204bf852af1e730adc53a3c99317cd648db56cff70d98a979d4";

/// Digest-gated native implementation for a bundled rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativeFastPath {
    StripFullMessage,
    CefSeverity,
    SyslogSeverity,
    FalcoNormalize,
    NetflowToOcsf,
}

impl NativeFastPath {
    pub const fn name(self) -> &'static str {
        match self {
            Self::StripFullMessage => "strip_full_message",
            Self::CefSeverity => "cef_severity",
            Self::SyslogSeverity => "syslog_severity",
            Self::FalcoNormalize => "falco_normalize",
            Self::NetflowToOcsf => "netflow_to_ocsf",
        }
    }

    pub(crate) fn from_digest(digest: &str) -> Option<Self> {
        match digest {
            DIGEST_STRIP_FULL_MESSAGE => Some(Self::StripFullMessage),
            DIGEST_CEF_SEVERITY => Some(Self::CefSeverity),
            DIGEST_SYSLOG_SEVERITY => Some(Self::SyslogSeverity),
            DIGEST_FALCO_NORMALIZE => Some(Self::FalcoNormalize),
            DIGEST_NETFLOW_TO_OCSF => Some(Self::NetflowToOcsf),
            _ => None,
        }
    }

    /// Runs the native fast path on a `serde_json::Value`.
    /// Returns `false` if an input shape requires full `zen-engine` fallback.
    pub(crate) fn apply_value(self, value: &mut Value) -> bool {
        let Some(obj) = value.as_object_mut() else {
            return false;
        };
        match self {
            Self::StripFullMessage => {
                obj.remove("full_message");
                true
            }
            Self::CefSeverity => apply_cef_severity(obj),
            Self::SyslogSeverity => apply_syslog_severity(obj),
            Self::FalcoNormalize => apply_falco_normalize(obj),
            Self::NetflowToOcsf => netflow::apply_netflow_to_ocsf(obj),
        }
    }
}

/// Computes the canonical SHA-256 digest (`sha256:<hex>`) of a parsed JSON document
/// using sorted object keys and compact separators (insensitive to whitespace or
/// object key ordering from JSONB round-trips, sensitive to any content change).
pub fn canonical_jdm_digest(value: &Value) -> String {
    let mut hasher = Sha256::new();
    write_canonical_json(value, &mut hasher);
    format!("sha256:{}", hex::encode(hasher.finalize()))
}

fn write_canonical_json(value: &Value, hasher: &mut Sha256) {
    match value {
        Value::Object(map) => {
            let sorted: BTreeMap<&str, &Value> = map.iter().map(|(k, v)| (k.as_str(), v)).collect();
            hasher.update(b"{");
            for (i, (k, v)) in sorted.into_iter().enumerate() {
                if i > 0 {
                    hasher.update(b",");
                }
                if let Ok(encoded_key) = serde_json::to_string(k) {
                    hasher.update(encoded_key.as_bytes());
                }
                hasher.update(b":");
                write_canonical_json(v, hasher);
            }
            hasher.update(b"}");
        }
        Value::Array(items) => {
            hasher.update(b"[");
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    hasher.update(b",");
                }
                write_canonical_json(item, hasher);
            }
            hasher.update(b"]");
        }
        scalar => {
            if let Ok(encoded) = serde_json::to_string(scalar) {
                hasher.update(encoded.as_bytes());
            }
        }
    }
}

/// Returns `true` when a JDM rule graph is a pure identity mapping
/// (`inputNode` connected directly to `outputNode` with no other nodes).
pub(crate) fn is_passthrough_jdm(raw_json: &Value) -> bool {
    let Some(obj) = raw_json.as_object() else {
        return false;
    };
    let (Some(nodes), Some(edges)) = (
        obj.get("nodes").and_then(Value::as_array),
        obj.get("edges").and_then(Value::as_array),
    ) else {
        return false;
    };

    if nodes.is_empty() || edges.is_empty() {
        return false;
    }

    let mut input_ids = HashSet::new();
    let mut output_ids = HashSet::new();

    for node in nodes {
        let Some(node_obj) = node.as_object() else {
            return false;
        };
        let (Some(id), Some(kind)) = (
            node_obj.get("id").and_then(Value::as_str),
            node_obj.get("type").and_then(Value::as_str),
        ) else {
            return false;
        };
        match kind {
            "inputNode" => {
                input_ids.insert(id);
            }
            "outputNode" => {
                output_ids.insert(id);
            }
            _ => return false,
        }
    }

    if input_ids.is_empty() || output_ids.is_empty() {
        return false;
    }

    let mut has_direct_edge = false;
    for edge in edges {
        let Some(edge_obj) = edge.as_object() else {
            return false;
        };
        let (Some(src), Some(dst)) = (
            edge_obj.get("sourceId").and_then(Value::as_str),
            edge_obj.get("targetId").and_then(Value::as_str),
        ) else {
            return false;
        };
        if input_ids.contains(src) && output_ids.contains(dst) {
            has_direct_edge = true;
        } else {
            return false;
        }
    }

    has_direct_edge
}

/// Automatically infers a conservative skip guard for known bundled rules.
pub(crate) fn infer_bundled_guard(digest: &str) -> Option<RuleGuard> {
    match digest {
        DIGEST_STRIP_FULL_MESSAGE => Some(RuleGuard::Exists {
            field: "full_message".to_owned(),
        }),
        DIGEST_CEF_SEVERITY => Some(RuleGuard::AnyOf {
            guards: vec![
                RuleGuard::Contains {
                    field: "short_message".to_owned(),
                    needle: "|".to_owned(),
                },
                RuleGuard::Contains {
                    field: "body".to_owned(),
                    needle: "|".to_owned(),
                },
                // With no CEF match the rule re-emits `severity`, which turns a
                // numeric severity into a Zen decimal; it must still run then.
                RuleGuard::IsNumber {
                    field: "severity".to_owned(),
                },
            ],
        }),
        DIGEST_SYSLOG_SEVERITY => Some(RuleGuard::Exists {
            field: "level".to_owned(),
        }),
        DIGEST_CORAZA_WAF => Some(RuleGuard::AnyOf {
            guards: vec![
                RuleGuard::Contains {
                    field: "short_message".to_owned(),
                    needle: "envoy-coraza-waf:".to_owned(),
                },
                RuleGuard::Contains {
                    field: "body".to_owned(),
                    needle: "envoy-coraza-waf:".to_owned(),
                },
                // expr15 in coraza_waf.json checks `"request_query"` independently.
                RuleGuard::Contains {
                    field: "short_message".to_owned(),
                    needle: "\"request_query\"".to_owned(),
                },
                RuleGuard::Contains {
                    field: "body".to_owned(),
                    needle: "\"request_query\"".to_owned(),
                },
            ],
        }),
        _ => None,
    }
}

fn coalesce_str<'a>(obj: &'a Map<String, Value>, fields: &[&str]) -> Option<Option<&'a str>> {
    for field in fields {
        match obj.get(*field) {
            None | Some(Value::Null) => continue,
            Some(Value::String(s)) => return Some(Some(s.as_str())),
            Some(_) => return None, // non-string -> fall back to zen-engine
        }
    }
    Some(None)
}

fn apply_cef_severity(obj: &mut Map<String, Value>) -> bool {
    let Some(msg_opt) = coalesce_str(obj, &["short_message", "body"]) else {
        return false;
    };
    let msg = msg_opt.unwrap_or("");
    let mapped = if msg.contains("|9|") || msg.contains("|10|") {
        Some("Very High")
    } else if msg.contains("|7|") || msg.contains("|8|") {
        Some("High")
    } else if msg.contains("|4|") || msg.contains("|5|") || msg.contains("|6|") {
        Some("Medium")
    } else if msg.contains("|0|")
        || msg.contains("|1|")
        || msg.contains("|2|")
        || msg.contains("|3|")
    {
        Some("Low")
    } else {
        None
    };

    if let Some(sev) = mapped {
        obj.insert("severity".to_owned(), Value::String(sev.to_owned()));
    } else if matches!(obj.get("severity"), Some(Value::Number(_))) {
        // Zen normalizes returned numbers to 96-bit decimal; fall back to keep parity.
        return false;
    }
    true
}

fn apply_syslog_severity(obj: &mut Map<String, Value>) -> bool {
    let has_severity_text = match obj.get("severity_text") {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.is_empty(),
        Some(_) => return false,
    };
    if has_severity_text {
        if matches!(obj.get("severity_number"), Some(Value::Number(_))) {
            return false;
        }
        return true;
    }

    let level = match obj.get("level") {
        None | Some(Value::Null) => return true,
        Some(Value::Number(n)) => {
            let Some(f) = n.as_f64() else {
                return false;
            };
            if f.fract() != 0.0 {
                return false;
            }
            f as i64
        }
        Some(_) => return false,
    };

    let (text, number) = match level {
        0..=2 => ("FATAL", 21),
        3 => ("ERROR", 19),
        4 => ("WARN", 15),
        5 | 6 => ("INFO", 9),
        7 => ("DEBUG", 5),
        _ => {
            if matches!(obj.get("severity_number"), Some(Value::Number(_))) {
                return false;
            }
            return true;
        }
    };

    obj.insert("severity_text".to_owned(), Value::String(text.to_owned()));
    obj.insert(
        "severity_number".to_owned(),
        Value::Number(Number::from(number)),
    );
    true
}

fn apply_falco_normalize(obj: &mut Map<String, Value>) -> bool {
    // Evaluate all expressions against the ORIGINAL input before writing any field.
    let body = match coalesce_str(obj, &["output", "body", "message"]) {
        Some(opt) => opt.unwrap_or("").to_owned(),
        None => return false,
    };
    let event_name = match coalesce_str(obj, &["rule", "event_name"]) {
        Some(opt) => opt.unwrap_or("Falco Event").to_owned(),
        None => return false,
    };
    let severity_text = match coalesce_str(obj, &["priority", "severity_text", "severity"]) {
        Some(opt) => opt.unwrap_or("INFO").to_owned(),
        None => return false,
    };
    let severity = match coalesce_str(obj, &["priority", "severity", "severity_text"]) {
        Some(opt) => opt.unwrap_or("INFO").to_owned(),
        None => return false,
    };

    obj.insert("source".to_owned(), Value::String("falco".to_owned()));
    obj.insert("service_name".to_owned(), Value::String("falco".to_owned()));
    obj.insert("body".to_owned(), Value::String(body));
    obj.insert("event_name".to_owned(), Value::String(event_name));
    obj.insert("severity_text".to_owned(), Value::String(severity_text));
    obj.insert("severity".to_owned(), Value::String(severity));
    true
}

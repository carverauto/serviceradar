//! The versioned rule bundle core publishes for collectors.
//!
//! A bundle names the stream and subject it applies to and carries every rule
//! in evaluation order, each as the JDM text to compile. Its digest covers all
//! of that, so two bundles with one digest normalize identically, and a reader
//! can reject a document that was altered or truncated.

use crate::guard::RuleGuard;
use crate::{Error, RuleSet};
use serde::Deserialize;
use sha2::{Digest, Sha256};

pub const BUNDLE_SCHEMA: &str = "serviceradar.zen.ruleset.v1";

#[derive(Debug, thiserror::Error)]
pub enum BundleError {
    #[error("invalid Zen rule bundle: {0}")]
    Document(serde_json::Error),
    #[error("unsupported Zen rule bundle schema {0:?}")]
    Schema(String),
    #[error("Zen rule bundle declares digest {declared} but its content has {computed}")]
    Digest { declared: String, computed: String },
    #[error("Zen rule bundle is for stream {stream_name:?} subject {subject:?}")]
    Scope {
        stream_name: String,
        subject: String,
    },
    #[error(transparent)]
    Rules(#[from] Error),
}

#[derive(Deserialize)]
struct Document {
    schema: String,
    stream_name: String,
    subject: String,
    rules: Vec<Rule>,
    digest: String,
}

#[derive(Deserialize)]
struct Rule {
    key: String,
    jdm: String,
    /// Optional manifest guard. Covered by the digest only when present, so a
    /// bundle without guards keeps the digest it has always had.
    #[serde(default)]
    guard: Option<RuleGuard>,
}

/// A bundle whose digest matched and whose rules all compiled.
#[derive(Clone)]
pub struct RuleBundle {
    pub stream_name: String,
    pub subject: String,
    /// Identifies this exact ordered content; the ruleset version.
    pub digest: String,
    pub rules: RuleSet,
}

impl RuleBundle {
    /// Accepts a bundle only as a whole. A bundle with no rules is valid.
    pub fn parse(document: &[u8]) -> Result<Self, BundleError> {
        let document: Document = serde_json::from_slice(document).map_err(BundleError::Document)?;
        if document.schema != BUNDLE_SCHEMA {
            return Err(BundleError::Schema(document.schema));
        }
        let digest_rules: Vec<(&str, &str, Option<&RuleGuard>)> = document
            .rules
            .iter()
            .map(|rule| (rule.key.as_str(), rule.jdm.as_str(), rule.guard.as_ref()))
            .collect();
        let computed = bundle_digest(&document.stream_name, &document.subject, &digest_rules)?;
        if computed != document.digest {
            return Err(BundleError::Digest {
                declared: document.digest,
                computed,
            });
        }
        let rules_with_guards: Vec<(&str, &str, Option<RuleGuard>)> = document
            .rules
            .iter()
            .map(|rule| (rule.key.as_str(), rule.jdm.as_str(), rule.guard.clone()))
            .collect();
        Ok(Self {
            rules: RuleSet::compile_with_guards(&rules_with_guards)?,
            stream_name: document.stream_name,
            subject: document.subject,
            digest: document.digest,
        })
    }
}

/// SHA-256 over the schema, stream, subject and each rule's key and JDM text
/// in order, every part framed as `<byte length>:<bytes>`. A rule that carries
/// a guard adds its canonical JSON (sorted keys, compact) framed as
/// `g<byte length>:<bytes>`; the `g` cannot begin an ordinary part, so a
/// guard can never be mistaken for the next rule's key.
pub(crate) fn bundle_digest(
    stream_name: &str,
    subject: &str,
    rules: &[(&str, &str, Option<&RuleGuard>)],
) -> Result<String, BundleError> {
    let mut hash = Sha256::new();
    let mut part = |prefix: &str, bytes: &str| {
        hash.update(prefix);
        hash.update(bytes.len().to_string());
        hash.update(":");
        hash.update(bytes);
    };
    part("", BUNDLE_SCHEMA);
    part("", stream_name);
    part("", subject);
    for (key, jdm, guard) in rules {
        part("", key);
        part("", jdm);
        if let Some(guard) = guard {
            let value = serde_json::to_value(guard).map_err(BundleError::Document)?;
            part("g", &canonical_json(&value));
        }
    }
    Ok(format!("sha256:{}", hex::encode(hash.finalize())))
}

fn canonical_json(value: &serde_json::Value) -> String {
    match value {
        serde_json::Value::Object(map) => {
            let mut entries: Vec<(&String, &serde_json::Value)> = map.iter().collect();
            entries.sort_by(|a, b| a.0.cmp(b.0));
            let body: Vec<String> = entries
                .into_iter()
                .map(|(k, v)| {
                    format!(
                        "{}:{}",
                        serde_json::Value::from(k.as_str()),
                        canonical_json(v)
                    )
                })
                .collect();
            format!("{{{}}}", body.join(","))
        }
        serde_json::Value::Array(items) => {
            let body: Vec<String> = items.iter().map(canonical_json).collect();
            format!("[{}]", body.join(","))
        }
        scalar => scalar.to_string(),
    }
}

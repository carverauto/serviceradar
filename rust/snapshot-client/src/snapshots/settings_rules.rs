use crate::manifest::SnapshotError;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

// ---------------------------------------------------------------------------
// 1. TelemetryWriterSettingsSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TelemetryWriterSettingsSnapshot {
    #[serde(default)]
    pub flush_rows: BTreeMap<String, usize>,
    #[serde(default)]
    pub flush_bytes: BTreeMap<String, usize>,
    #[serde(default)]
    pub flush_age_ms: BTreeMap<String, u64>,
    #[serde(default)]
    pub load_concurrency_min: BTreeMap<String, usize>,
    #[serde(default)]
    pub load_concurrency_max: BTreeMap<String, usize>,
    #[serde(default)]
    pub max_ack_pending: Option<usize>,
    pub pull_batch_size: Option<usize>,
    pub pull_max_bytes: Option<usize>,
    pub pull_expires_ms: Option<u64>,
    pub progress_interval_ms: Option<u64>,
    pub ack_wait_ms: Option<u64>,
    pub load_concurrency_increase_after_successes: Option<usize>,
    #[serde(default)]
    pub max_in_flight_messages: Option<usize>,
    #[serde(default)]
    pub max_in_flight_bytes: Option<usize>,
    #[serde(default)]
    pub dataset_max_in_flight_messages: BTreeMap<String, usize>,
    #[serde(default)]
    pub dataset_max_in_flight_bytes: BTreeMap<String, usize>,
    #[serde(default)]
    pub candidate_inline_max_bytes: Option<usize>,
    #[serde(default)]
    pub publish_retry_backoff_max_ms: Option<u64>,
    #[serde(default)]
    pub bucket_counts: BTreeMap<String, u32>,
}

impl TelemetryWriterSettingsSnapshot {
    pub fn flush_rows_for(&self, dataset: &str, default: usize) -> usize {
        self.flush_rows.get(dataset).copied().unwrap_or(default)
    }

    pub fn flush_bytes_for(&self, dataset: &str, default: usize) -> usize {
        self.flush_bytes.get(dataset).copied().unwrap_or(default)
    }

    pub fn flush_age_ms_for(&self, dataset: &str, default: u64) -> u64 {
        self.flush_age_ms.get(dataset).copied().unwrap_or(default)
    }

    pub fn load_concurrency_bounds_for(
        &self,
        dataset: &str,
        default_min: usize,
        default_max: usize,
    ) -> (usize, usize) {
        let min = self
            .load_concurrency_min
            .get(dataset)
            .copied()
            .unwrap_or(default_min)
            .max(1);
        let max = self
            .load_concurrency_max
            .get(dataset)
            .copied()
            .unwrap_or(default_max)
            .max(min);
        (min, max)
    }

    pub fn bucket_count_for(&self, dataset: &str, default: u32) -> u32 {
        self.bucket_counts.get(dataset).copied().unwrap_or(default)
    }

    pub fn max_in_flight_messages_for(&self, dataset: &str, default: usize) -> usize {
        self.dataset_max_in_flight_messages
            .get(dataset)
            .copied()
            .unwrap_or(usize::MAX)
            .min(self.pull_batch_size.unwrap_or(default))
            .max(1)
    }

    pub fn max_in_flight_bytes_for(&self, dataset: &str, default: usize) -> usize {
        self.dataset_max_in_flight_bytes
            .get(dataset)
            .copied()
            .unwrap_or(usize::MAX)
            .min(self.pull_max_bytes.unwrap_or(default))
            .max(1)
    }

    pub fn publish_retry_backoff_max_ms_or(&self, default: u64) -> u64 {
        self.publish_retry_backoff_max_ms
            .unwrap_or(default)
            .max(1_000)
    }
}

// ---------------------------------------------------------------------------
// 2. RuleSetSnapshot
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct RawRuleSetSnapshot {
    #[serde(default)]
    version: u64,
    #[serde(default)]
    stateful_rules: Vec<serviceradar_rule_index::StatefulRule>,
    #[serde(default)]
    promotion_rules: Vec<serviceradar_rule_index::PromotionRule>,
    #[serde(default)]
    event_rules: Vec<serviceradar_rule_index::StatefulRule>,
    #[serde(default)]
    metric_rules: Vec<serviceradar_rule_index::StatefulRule>,
    #[serde(default)]
    log_rules: Vec<serviceradar_rule_index::StatefulRule>,
}

#[derive(Clone)]
pub struct RuleSetSnapshot {
    pub index: Arc<serviceradar_rule_index::CompiledRuleIndex>,
}

impl std::fmt::Debug for RuleSetSnapshot {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.index.stats().fmt(f)
    }
}

impl RuleSetSnapshot {
    pub fn from_bytes(payload: &[u8]) -> Result<Self, SnapshotError> {
        use serviceradar_rule_index::{CompiledRuleIndex, Signal};
        let invalid = |reason: String| SnapshotError::Decode {
            name: "rule_set".to_owned(),
            version: 0,
            reason,
        };
        let raw: RawRuleSetSnapshot = serde_json::from_slice(payload)
            .map_err(|err| invalid(err.to_string()))?;
        let mut rules = serviceradar_rule_index::RuleSetSnapshot {
            version: raw.version,
            promotion_rules: raw.promotion_rules,
            ..Default::default()
        };
        for rule in raw.stateful_rules {
            match rule.signal {
                Signal::Log => rules.log_rules.push(rule),
                Signal::Metric => rules.metric_rules.push(rule),
                Signal::Event => rules.event_rules.push(rule),
            }
        }
        for (slot, typed, signal) in [
            (&mut rules.event_rules, raw.event_rules, Signal::Event),
            (&mut rules.metric_rules, raw.metric_rules, Signal::Metric),
            (&mut rules.log_rules, raw.log_rules, Signal::Log),
        ] {
            if typed.iter().any(|r| r.signal != signal)
                || (!slot.is_empty() && !typed.is_empty() && *slot != typed)
            {
                return Err(invalid("inconsistent signal rules".to_owned()));
            }
            if slot.is_empty() {
                *slot = typed;
            }
        }
        if rules.log_rules.iter().chain(&rules.metric_rules).chain(&rules.event_rules)
            .any(|rule| rule.rule_id.len() > 131_072)
        {
            return Err(invalid("candidate rule identifier too large".into()));
        }
        let index = CompiledRuleIndex::compile(rules).map_err(|err| invalid(err.to_string()))?;
        Ok(Self { index: Arc::new(index) })
    }
}

// ---------------------------------------------------------------------------
// 3. ZenBundleSnapshot
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct RawZenBundleSnapshot {
    #[serde(default)]
    bundles: Vec<serde_json::Value>,
}

#[derive(Clone)]
pub struct ZenBundleSnapshot {
    bundles: HashMap<String, HashMap<String, serviceradar_zen_normalize::RuleBundle>>,
}

impl std::fmt::Debug for ZenBundleSnapshot {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.bundles.keys()).finish()
    }
}

impl ZenBundleSnapshot {
    pub fn from_bytes(payload: &[u8]) -> Result<Self, SnapshotError> {
        let invalid = |reason: String| SnapshotError::Decode {
            name: "zen_bundle".into(), version: 0, reason,
        };
        let raw: RawZenBundleSnapshot =
            serde_json::from_slice(payload).map_err(|err| invalid(err.to_string()))?;
        let mut snapshot = Self { bundles: HashMap::new() };
        for document in raw.bundles {
            let entry = serviceradar_zen_normalize::RuleBundle::parse(document.to_string().as_bytes())
                .map_err(|err| invalid(err.to_string()))?;
            let subjects = snapshot.bundles.entry(entry.stream_name.clone()).or_default();
            if subjects.insert(entry.subject.clone(), entry).is_some() {
                return Err(invalid("duplicate Zen stream and subject".into()));
            }
        }
        Ok(snapshot)
    }

    pub fn bundle_for(&self, stream: &str, subject: &str) -> Option<&serviceradar_zen_normalize::RuleBundle> {
        self.bundles.get(stream)?.get(subject)
    }
}

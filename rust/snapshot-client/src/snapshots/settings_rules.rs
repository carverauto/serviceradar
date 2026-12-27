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
    pub otlp_log_subjects: Vec<String>,
    #[serde(default)]
    pub otlp_prefixes: Vec<String>,
    #[serde(default, deserialize_with = "positive_limits")]
    pub flush_rows: BTreeMap<String, u32>,
    #[serde(default, deserialize_with = "positive_limits")]
    pub flush_bytes: BTreeMap<String, u64>,
    #[serde(default, deserialize_with = "positive_limits")]
    pub flush_age_ms: BTreeMap<String, u64>,
    #[serde(default, deserialize_with = "positive_limits")]
    pub load_concurrency_min: BTreeMap<String, usize>,
    #[serde(default, deserialize_with = "positive_limits")]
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
    #[serde(default, deserialize_with = "candidate_limit")]
    pub candidate_inline_max_bytes: Option<usize>,
    #[serde(default)]
    pub publish_retry_backoff_max_ms: Option<u64>,
    #[serde(default, deserialize_with = "bucket_counts")]
    pub bucket_counts: BTreeMap<String, u32>,
}

pub const MAX_CANDIDATE_BYTES: usize = 524_288;

fn candidate_limit<'de, D: serde::Deserializer<'de>>(
    decoder: D,
) -> Result<Option<usize>, D::Error> {
    match Option::<usize>::deserialize(decoder)? {
        Some(n @ 1..=MAX_CANDIDATE_BYTES) => Ok(Some(n)),
        None => Ok(None),
        _ => Err(serde::de::Error::custom(
            "invalid candidate_inline_max_bytes",
        )),
    }
}

#[test]
fn candidate_limits_reject_out_of_range_snapshots() {
    for (limit, valid) in [(0, false), (1, true), (524_288, true), (524_289, false)] {
        let json = serde_json::json!({"candidate_inline_max_bytes": limit});
        assert_eq!(
            serde_json::from_value::<TelemetryWriterSettingsSnapshot>(json).is_ok(),
            valid
        );
    }
}

fn positive_limits<'de, D, T>(decoder: D) -> Result<BTreeMap<String, T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: TryFrom<u64>,
{
    Ok(BTreeMap::<String, serde_json::Value>::deserialize(decoder)?
        .into_iter()
        .filter_map(|(key, value)| {
            let n = value.as_u64().filter(|&n| n > 0)?;
            Some((key, T::try_from(n).ok()?))
        })
        .collect())
}

fn bucket_counts<'de, D: serde::Deserializer<'de>>(
    decoder: D,
) -> Result<BTreeMap<String, u32>, D::Error> {
    let mut counts = positive_limits(decoder)?;
    counts.retain(|_, count| *count <= 1024);
    Ok(counts)
}

impl TelemetryWriterSettingsSnapshot {
    pub fn flush_rows_for(&self, dataset: &str, default: u32) -> u32 {
        self.flush_rows.get(dataset).copied().unwrap_or(default)
    }

    pub fn flush_bytes_for(&self, dataset: &str, default: u64) -> u64 {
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

    pub fn publish_retry_backoff_max_ms_or(&self, default: u64) -> u64 {
        self.publish_retry_backoff_max_ms
            .unwrap_or(default)
            .max(1_000)
    }
}

// ---------------------------------------------------------------------------
// 2. RuleSetSnapshot
// ---------------------------------------------------------------------------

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
        let rules: serviceradar_rule_index::RuleSetSnapshot =
            serde_json::from_slice(payload).map_err(|err| invalid(err.to_string()))?;
        for (typed, signal) in [
            (&rules.event_rules, Signal::Event),
            (&rules.metric_rules, Signal::Metric),
            (&rules.log_rules, Signal::Log),
        ] {
            if typed.iter().any(|r| r.signal != signal) {
                return Err(invalid("inconsistent signal rules".to_owned()));
            }
        }
        if rules
            .log_rules
            .iter()
            .chain(&rules.metric_rules)
            .chain(&rules.event_rules)
            .any(|rule| rule.rule_id.len() > 131_072)
        {
            return Err(invalid("candidate rule identifier too large".into()));
        }
        let index = CompiledRuleIndex::compile(rules).map_err(|err| invalid(err.to_string()))?;
        Ok(Self {
            index: Arc::new(index),
        })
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
            name: "zen_bundle".into(),
            version: 0,
            reason,
        };
        let raw: RawZenBundleSnapshot =
            serde_json::from_slice(payload).map_err(|err| invalid(err.to_string()))?;
        let mut snapshot = Self {
            bundles: HashMap::new(),
        };
        for document in raw.bundles {
            let entry =
                serviceradar_zen_normalize::RuleBundle::parse(document.to_string().as_bytes())
                    .map_err(|err| invalid(err.to_string()))?;
            let subjects = snapshot
                .bundles
                .entry(entry.stream_name.clone())
                .or_default();
            if subjects.insert(entry.subject.clone(), entry).is_some() {
                return Err(invalid("duplicate Zen stream and subject".into()));
            }
        }
        Ok(snapshot)
    }

    pub fn bundle_for(
        &self,
        stream: &str,
        subject: &str,
    ) -> Option<&serviceradar_zen_normalize::RuleBundle> {
        self.bundles.get(stream)?.get(subject)
    }
}

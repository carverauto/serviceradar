use super::CidrPrefix;
use crate::manifest::SnapshotError;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

// ---------------------------------------------------------------------------
// 7. NetworkTriesSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct TrieNode<V> {
    value: Option<V>,
    children: [Option<usize>; 2],
}

impl<V> Default for TrieNode<V> {
    fn default() -> Self {
        Self {
            value: None,
            children: [None, None],
        }
    }
}

/// Compact longest-prefix-match binary radix trie for IPv4 and IPv6 addresses.
#[derive(Debug, Clone)]
pub struct PrefixTable<V> {
    v4_nodes: Vec<TrieNode<V>>,
    v6_nodes: Vec<TrieNode<V>>,
}

impl<V> Default for PrefixTable<V> {
    fn default() -> Self {
        Self {
            v4_nodes: vec![TrieNode::default()],
            v6_nodes: vec![TrieNode::default()],
        }
    }
}

impl<V> PrefixTable<V> {
    pub fn insert(&mut self, prefix: CidrPrefix, value: V) {
        match prefix {
            CidrPrefix::V4 {
                network,
                prefix_len,
                ..
            } => {
                let mut idx = 0usize;
                for shift in (32 - prefix_len..32).rev() {
                    let bit = ((network >> shift) & 1) as usize;
                    if self.v4_nodes[idx].children[bit].is_none() {
                        let next_idx = self.v4_nodes.len();
                        self.v4_nodes.push(TrieNode::default());
                        self.v4_nodes[idx].children[bit] = Some(next_idx);
                    }
                    idx = self.v4_nodes[idx].children[bit].unwrap();
                }
                self.v4_nodes[idx].value = Some(value);
            }
            CidrPrefix::V6 {
                network,
                prefix_len,
                ..
            } => {
                let mut idx = 0usize;
                for shift in (128 - prefix_len..128).rev() {
                    let bit = ((network >> shift) & 1) as usize;
                    if self.v6_nodes[idx].children[bit].is_none() {
                        let next_idx = self.v6_nodes.len();
                        self.v6_nodes.push(TrieNode::default());
                        self.v6_nodes[idx].children[bit] = Some(next_idx);
                    }
                    idx = self.v6_nodes[idx].children[bit].unwrap();
                }
                self.v6_nodes[idx].value = Some(value);
            }
        }
    }

    pub fn longest_match(&self, ip: IpAddr) -> Option<&V> {
        match ip {
            IpAddr::V4(v4) => self.lookup_v4(v4),
            IpAddr::V6(v6) => self.lookup_v6(v6),
        }
    }

    fn lookup_v4(&self, ip: Ipv4Addr) -> Option<&V> {
        let bits = u32::from(ip);
        let mut idx = 0usize;
        let mut best = self.v4_nodes[0].value.as_ref();
        for shift in (0..32).rev() {
            let bit = ((bits >> shift) & 1) as usize;
            let Some(next) = self.v4_nodes[idx].children[bit] else {
                break;
            };
            idx = next;
            if let Some(value) = self.v4_nodes[idx].value.as_ref() {
                best = Some(value);
            }
        }
        best
    }

    fn lookup_v6(&self, ip: Ipv6Addr) -> Option<&V> {
        let bits = u128::from(ip);
        let mut idx = 0usize;
        let mut best = self.v6_nodes[0].value.as_ref();
        for shift in (0..128).rev() {
            let bit = ((bits >> shift) & 1) as usize;
            let Some(next) = self.v6_nodes[idx].children[bit] else {
                break;
            };
            idx = next;
            if let Some(value) = self.v6_nodes[idx].value.as_ref() {
                best = Some(value);
            }
        }
        best
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GeoEntry {
    #[serde(default)]
    pub country_code: Option<String>,
    #[serde(default)]
    pub region: Option<String>,
    #[serde(default)]
    pub city: Option<String>,
    #[serde(default)]
    pub asn: Option<u32>,
    #[serde(default)]
    pub lat: Option<f64>,
    #[serde(default)]
    pub lon: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderPrefixEntry {
    pub cidr: String,
    pub provider: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PrefixTagEntry {
    pub cidr: String,
    #[serde(default)]
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GeoPrefixEntry {
    pub cidr: String,
    pub geo: GeoEntry,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawNetworkTriesSnapshot {
    #[serde(default)]
    pub prefix_tag_enrichment_enabled: bool,
    #[serde(default)]
    pub geo_tag_derivation_enabled: bool,
    #[serde(default)]
    pub providers: Vec<ProviderPrefixEntry>,
    #[serde(default)]
    pub prefix_tags: Vec<PrefixTagEntry>,
    #[serde(default)]
    pub geo: Vec<GeoPrefixEntry>,
}

/// Pre-built IP radix tries for provider, prefix-tag, and geo enrichment.
#[derive(Debug, Clone, Default)]
pub struct NetworkTriesSnapshot {
    providers: PrefixTable<String>,
    prefix_tags: PrefixTable<Vec<String>>,
    geo: PrefixTable<GeoEntry>,
}

impl NetworkTriesSnapshot {
    pub fn from_raw(raw: RawNetworkTriesSnapshot) -> Result<Self, SnapshotError> {
        let mut providers = PrefixTable::default();
        for entry in raw.providers {
            let prefix = CidrPrefix::parse(&entry.cidr).map_err(|reason| SnapshotError::Build {
                name: "network_tries".to_string(),
                version: 0,
                reason,
            })?;
            providers.insert(prefix, entry.provider);
        }

        let mut entries = Vec::new();
        for entry in raw.prefix_tags {
            let prefix = CidrPrefix::parse(&entry.cidr).map_err(|reason| SnapshotError::Build {
                name: "network_tries".to_string(),
                version: 0,
                reason,
            })?;
            if raw.prefix_tag_enrichment_enabled {
                entries.push((prefix, entry.tags));
            }
        }

        let mut geo = PrefixTable::default();
        for entry in raw.geo {
            let prefix = CidrPrefix::parse(&entry.cidr).map_err(|reason| SnapshotError::Build {
                name: "network_tries".to_string(),
                version: 0,
                reason,
            })?;
            if raw.prefix_tag_enrichment_enabled && raw.geo_tag_derivation_enabled {
                let mut tags = Vec::new();
                if let Some(country) = entry.geo.country_code.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    tags.push(format!("geo:country:{}", country.to_lowercase()));
                }
                if let Some(asn) = entry.geo.asn {
                    tags.push(format!("geo:asn:{asn}"));
                }
                if !tags.is_empty() {
                    entries.push((prefix, tags));
                }
            }
            geo.insert(prefix, entry.geo);
        }
        entries.sort_by_key(|(prefix, _)| match prefix {
            CidrPrefix::V4 { prefix_len, .. } | CidrPrefix::V6 { prefix_len, .. } => *prefix_len,
        });
        let mut prefix_tags = PrefixTable::<Vec<String>>::default();
        for (prefix, tags) in entries {
            let ip = match prefix {
                CidrPrefix::V4 { network, .. } => IpAddr::V4(network.into()),
                CidrPrefix::V6 { network, .. } => IpAddr::V6(network.into()),
            };
            let mut merged = prefix_tags.longest_match(ip).cloned().unwrap_or_default();
            for tag in tags {
                if !merged.contains(&tag) {
                    merged.push(tag);
                }
            }
            prefix_tags.insert(prefix, merged);
        }

        Ok(Self {
            providers,
            prefix_tags,
            geo,
        })
    }

    pub fn provider_for(&self, ip: IpAddr) -> Option<&str> {
        self.providers.longest_match(ip).map(String::as_str)
    }

    pub fn prefix_tags_for(&self, ip: IpAddr) -> Option<&[String]> {
        self.prefix_tags.longest_match(ip).map(Vec::as_slice)
    }

    pub fn geo_for(&self, ip: IpAddr) -> Option<&GeoEntry> {
        self.geo.longest_match(ip)
    }
}

// ---------------------------------------------------------------------------
// 8. AxisMqttSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AxisEventRule {
    pub rule_id: String,
    pub topic_match: String,
    #[serde(default)]
    pub event_type: Option<String>,
    #[serde(default)]
    pub severity_id: Option<i32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MqttDeviceAttribution {
    pub client_id: String,
    pub device_uid: String,
    #[serde(default)]
    pub partition: Option<String>,
    #[serde(default)]
    pub topic_prefix: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawAxisMqttSnapshot {
    #[serde(default)]
    pub axis_event_rules: Vec<AxisEventRule>,
    #[serde(default)]
    pub mqtt_devices: Vec<MqttDeviceAttribution>,
}

#[derive(Debug, Clone, Default)]
pub struct AxisMqttSnapshot {
    axis_event_rules: Vec<AxisEventRule>,
    rules_by_topic: HashMap<String, Vec<usize>>,
    devices_by_client: HashMap<String, MqttDeviceAttribution>,
}

impl AxisMqttSnapshot {
    pub fn from_raw(raw: RawAxisMqttSnapshot) -> Result<Self, SnapshotError> {
        let mut rules_by_topic: HashMap<String, Vec<usize>> = HashMap::new();
        for (idx, rule) in raw.axis_event_rules.iter().enumerate() {
            rules_by_topic
                .entry(rule.topic_match.clone())
                .or_default()
                .push(idx);
        }
        let mut devices_by_client = HashMap::with_capacity(raw.mqtt_devices.len());
        for device in raw.mqtt_devices {
            devices_by_client.insert(device.client_id.clone(), device);
        }
        Ok(Self {
            axis_event_rules: raw.axis_event_rules,
            rules_by_topic,
            devices_by_client,
        })
    }

    pub fn rules_for_topic(&self, topic: &str) -> Vec<&AxisEventRule> {
        self.rules_by_topic
            .get(topic)
            .map(|indices| {
                indices
                    .iter()
                    .map(|&idx| &self.axis_event_rules[idx])
                    .collect()
            })
            .unwrap_or_default()
    }

    pub fn device_for_client(&self, client_id: &str) -> Option<&MqttDeviceAttribution> {
        self.devices_by_client.get(client_id)
    }
}

// ---------------------------------------------------------------------------
// 9. EdgeGrantsSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EdgeGrant {
    pub grant_id: String,
    pub agent_id: String,
    pub partition: String,
    pub spool_id: String,
    pub seq_start: u64,
    pub seq_end: u64,
    pub not_before_ns: i64,
    pub expires_at_ns: i64,
    pub signature: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RevokedInterval {
    pub revocation_id: String,
    pub agent_id: String,
    pub partition: String,
    #[serde(default)]
    pub spool_id: Option<String>,
    pub start_ns: i64,
    pub end_ns: i64,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawEdgeGrantsSnapshot {
    #[serde(default)]
    pub partitions: HashMap<String, String>,
    #[serde(default)]
    pub grants: Vec<EdgeGrant>,
    #[serde(default)]
    pub revoked_intervals: Vec<RevokedInterval>,
}

/// Active core-signed late-admission grants and revoked interval windows (D12).
#[derive(Debug, Clone, Default)]
pub struct EdgeGrantsSnapshot {
    partitions: HashMap<String, String>,
    grants_by_scope: HashMap<(String, String, String), Vec<EdgeGrant>>,
    revocations_by_agent: HashMap<(String, String), Vec<RevokedInterval>>,
}

impl EdgeGrantsSnapshot {
    pub fn from_raw(raw: RawEdgeGrantsSnapshot) -> Result<Self, SnapshotError> {
        let mut grants_by_scope: HashMap<(String, String, String), Vec<EdgeGrant>> = HashMap::new();
        for grant in raw.grants {
            grants_by_scope
                .entry((
                    grant.agent_id.clone(),
                    grant.partition.clone(),
                    grant.spool_id.clone(),
                ))
                .or_default()
                .push(grant);
        }

        let mut revocations_by_agent: HashMap<(String, String), Vec<RevokedInterval>> =
            HashMap::new();
        for interval in raw.revoked_intervals {
            revocations_by_agent
                .entry((interval.agent_id.clone(), interval.partition.clone()))
                .or_default()
                .push(interval);
        }

        Ok(Self {
            partitions: raw.partitions,
            grants_by_scope,
            revocations_by_agent,
        })
    }

    pub fn partition(&self, scope: &str) -> Option<&str> {
        self.partitions.get(scope).map(String::as_str).filter(|s| !s.is_empty())
    }

    pub fn is_interval_revoked(
        &self,
        agent_id: &str,
        partition: &str,
        spool_id: Option<&str>,
        timestamp_ns: i64,
    ) -> bool {
        let Some(intervals) = self
            .revocations_by_agent
            .get(&(agent_id.to_string(), partition.to_string()))
        else {
            return false;
        };
        intervals.iter().any(|interval| {
            let spool_matches = match (&interval.spool_id, spool_id) {
                (None, _) => true,
                (Some(expected), Some(actual)) => expected == actual,
                (Some(_), None) => false,
            };
            spool_matches && timestamp_ns >= interval.start_ns && timestamp_ns <= interval.end_ns
        })
    }

    pub fn find_active_grant(
        &self,
        agent_id: &str,
        partition: &str,
        spool_id: &str,
        seq: u64,
        now_ns: i64,
    ) -> Option<&EdgeGrant> {
        let grants = self.grants_by_scope.get(&(
            agent_id.to_string(),
            partition.to_string(),
            spool_id.to_string(),
        ))?;
        grants.iter().find(|grant| {
            seq >= grant.seq_start
                && seq <= grant.seq_end
                && now_ns >= grant.not_before_ns
                && now_ns <= grant.expires_at_ns
        })
    }

    /// Returns `true` only when the interval is not revoked and an active grant covers `(seq, now_ns)`.
    pub fn is_late_admission_allowed(
        &self,
        agent_id: &str,
        partition: &str,
        spool_id: &str,
        seq: u64,
        timestamp_ns: i64,
        now_ns: i64,
    ) -> bool {
        if self.is_interval_revoked(agent_id, partition, Some(spool_id), timestamp_ns) {
            return false;
        }
        self.find_active_grant(agent_id, partition, spool_id, seq, now_ns)
            .is_some()
    }
}

#[test]
fn prefix_settings_merge_active_sources_and_geo_once() {
    let mut raw: RawNetworkTriesSnapshot = serde_json::from_str(r#"{
        "prefix_tags":[{"cidr":"192.0.2.0/24","tags":["a"]},{"cidr":"192.0.2.0/24","tags":["b","a"]}],
        "geo":[{"cidr":"192.0.2.1/32","geo":{"country_code":"ZZ","asn":64503}}],
        "geo_tag_derivation_enabled":true
    }"#).unwrap();
    let ip = "192.0.2.1".parse().unwrap();
    assert!(NetworkTriesSnapshot::from_raw(raw.clone()).unwrap().prefix_tags_for(ip).is_none());
    raw.prefix_tag_enrichment_enabled = true;
    let tries = NetworkTriesSnapshot::from_raw(raw).unwrap();
    assert_eq!(tries.prefix_tags_for(ip).unwrap(), ["a", "b", "geo:country:zz", "geo:asn:64503"]);
    assert_eq!(tries.prefix_tags_for("192.0.2.2".parse().unwrap()).unwrap(), ["a", "b"]);
}

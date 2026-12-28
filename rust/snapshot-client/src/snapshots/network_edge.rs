use super::CidrPrefix;
use crate::manifest::SnapshotError;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

// ---------------------------------------------------------------------------
// 7. NetworkTriesSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
struct TrieNode {
    /// `(prefix_len, value_index)` of the longest prefix ending at this node's nibble depth.
    value: Option<(u8, u32)>,
    /// Child node indices (`0` = absent, since root is always index `0`).
    children: [u32; 16],
}

/// Compact longest-prefix-match stride-4 (nibble) radix trie for IPv4 and IPv6 addresses.
///
/// Lookup walks at most 8 nodes for IPv4 and 32 nodes for IPv6 with zero heap
/// allocations. Values live in a flat arena so prefix expansion for
/// non-multiple-of-4 prefix lengths only stores `(u8, u32)` handles without
/// requiring `V: Clone`.
#[derive(Debug, Clone)]
pub struct PrefixTable<V> {
    values: Vec<V>,
    v4_nodes: Vec<TrieNode>,
    v6_nodes: Vec<TrieNode>,
}

impl<V> Default for PrefixTable<V> {
    fn default() -> Self {
        Self {
            values: Vec::new(),
            v4_nodes: vec![TrieNode::default()],
            v6_nodes: vec![TrieNode::default()],
        }
    }
}

#[inline]
fn set_node_value(node: &mut TrieNode, prefix_len: u8, val_idx: u32) {
    if node
        .value
        .is_none_or(|(existing_len, _)| prefix_len >= existing_len)
    {
        node.value = Some((prefix_len, val_idx));
    }
}

#[inline]
fn ensure_child(nodes: &mut Vec<TrieNode>, parent: usize, nibble: usize) -> usize {
    let existing = nodes[parent].children[nibble];
    if existing != 0 {
        return existing as usize;
    }
    let next = u32::try_from(nodes.len()).expect("PrefixTable node index overflow");
    nodes.push(TrieNode::default());
    nodes[parent].children[nibble] = next;
    next as usize
}

fn insert_bits(
    nodes: &mut Vec<TrieNode>,
    network: u128,
    total_bits: u8,
    prefix_len: u8,
    val_idx: u32,
) {
    debug_assert!(prefix_len <= total_bits && total_bits.is_multiple_of(4));
    let full_nibbles = prefix_len / 4;
    let rem = prefix_len % 4;
    let mut idx = 0usize;
    for step in 0..full_nibbles {
        let shift = total_bits - (step + 1) * 4;
        let nibble = ((network >> shift) & 0x0f) as usize;
        idx = ensure_child(nodes, idx, nibble);
    }
    if rem == 0 {
        set_node_value(&mut nodes[idx], prefix_len, val_idx);
        return;
    }
    let shift = total_bits - (full_nibbles + 1) * 4;
    let span = 1usize << (4 - rem);
    let start = (((network >> shift) & 0x0f) as usize) & !(span - 1);
    for nibble in start..start + span {
        let child = ensure_child(nodes, idx, nibble);
        set_node_value(&mut nodes[child], prefix_len, val_idx);
    }
}

impl<V> PrefixTable<V> {
    pub fn insert(&mut self, prefix: CidrPrefix, value: V) {
        let val_idx = u32::try_from(self.values.len()).expect("PrefixTable value index overflow");
        self.values.push(value);
        match prefix {
            CidrPrefix::V4 {
                network,
                prefix_len,
                ..
            } => insert_bits(
                &mut self.v4_nodes,
                u128::from(network),
                32,
                prefix_len,
                val_idx,
            ),
            CidrPrefix::V6 {
                network,
                prefix_len,
                ..
            } => insert_bits(&mut self.v6_nodes, network, 128, prefix_len, val_idx),
        }
    }

    pub fn longest_match(&self, ip: IpAddr) -> Option<&V> {
        let val_idx = match ip {
            IpAddr::V4(v4) => self.lookup_v4(v4),
            IpAddr::V6(v6) => self.lookup_v6(v6),
        }?;
        self.values.get(val_idx as usize)
    }

    #[inline]
    fn lookup_v4(&self, ip: Ipv4Addr) -> Option<u32> {
        let bits = u32::from(ip);
        let mut idx = 0usize;
        let mut best = self.v4_nodes[0].value.map(|(_, v)| v);
        for shift in (0..=28).rev().step_by(4) {
            let nibble = ((bits >> shift) & 0x0f) as usize;
            let next = self.v4_nodes[idx].children[nibble];
            if next == 0 {
                break;
            }
            idx = next as usize;
            if let Some((_, val_idx)) = self.v4_nodes[idx].value {
                best = Some(val_idx);
            }
        }
        best
    }

    #[inline]
    fn lookup_v6(&self, ip: Ipv6Addr) -> Option<u32> {
        let bits = u128::from(ip);
        let mut idx = 0usize;
        let mut best = self.v6_nodes[0].value.map(|(_, v)| v);
        for shift in (0..=124).rev().step_by(4) {
            let nibble = ((bits >> shift) & 0x0f) as usize;
            let next = self.v6_nodes[idx].children[nibble];
            if next == 0 {
                break;
            }
            idx = next as usize;
            if let Some((_, val_idx)) = self.v6_nodes[idx].value {
                best = Some(val_idx);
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
                if let Some(country) = entry
                    .geo
                    .country_code
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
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
    pub grants: [(); 0],
    #[serde(default)]
    pub revoked_intervals: Vec<RevokedInterval>,
}

#[derive(Debug, Clone, Default)]
pub struct EdgeGrantsSnapshot {
    partitions: HashMap<String, String>,
    revocations_by_agent: HashMap<(String, String), Vec<RevokedInterval>>,
}

impl EdgeGrantsSnapshot {
    pub fn from_raw(raw: RawEdgeGrantsSnapshot) -> Result<Self, SnapshotError> {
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
            revocations_by_agent,
        })
    }

    pub fn partition(&self, scope: &str) -> Option<&str> {
        self.partitions
            .get(scope)
            .map(String::as_str)
            .filter(|s| !s.is_empty())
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
}

#[test]
fn prefix_settings_merge_active_sources_and_geo_once() {
    let mut raw: RawNetworkTriesSnapshot = serde_json::from_str(r#"{
        "prefix_tags":[{"cidr":"192.0.2.0/24","tags":["a"]},{"cidr":"192.0.2.0/24","tags":["b","a"]}],
        "geo":[{"cidr":"192.0.2.1/32","geo":{"country_code":"ZZ","asn":64503}}],
        "geo_tag_derivation_enabled":true
    }"#).unwrap();
    let ip = "192.0.2.1".parse().unwrap();
    assert!(
        NetworkTriesSnapshot::from_raw(raw.clone())
            .unwrap()
            .prefix_tags_for(ip)
            .is_none()
    );
    raw.prefix_tag_enrichment_enabled = true;
    let tries = NetworkTriesSnapshot::from_raw(raw).unwrap();
    assert_eq!(
        tries.prefix_tags_for(ip).unwrap(),
        ["a", "b", "geo:country:zz", "geo:asn:64503"]
    );
    assert_eq!(
        tries.prefix_tags_for("192.0.2.2".parse().unwrap()).unwrap(),
        ["a", "b"]
    );
}

#[test]
fn stride4_prefix_table_matches_reference_lpm_across_insertion_orders() {
    fn ref_lpm<'a>(entries: &'a [(CidrPrefix, &'a str)], ip: IpAddr) -> Option<&'a str> {
        let mut best: Option<(u8, &'a str)> = None;
        for &(prefix, val) in entries {
            if !prefix.matches(ip) {
                continue;
            }
            let len = match prefix {
                CidrPrefix::V4 { prefix_len, .. } | CidrPrefix::V6 { prefix_len, .. } => prefix_len,
            };
            if best.is_none_or(|(best_len, _)| len >= best_len) {
                best = Some((len, val));
            }
        }
        best.map(|(_, v)| v)
    }

    // Synthetic RFC 5737 / RFC 3849 prefixes covering every non-nibble edge case
    // including /0, /1, /7, /23, /24, /25, /28, /29, /31, /32, /48, /64, /127, /128.
    let v4_entries: Vec<(CidrPrefix, &str)> = [
        ("0.0.0.0/0", "v4-default"),
        ("128.0.0.0/1", "v4-high"),
        ("192.0.0.0/7", "v4-slash7"),
        ("192.0.2.0/23", "v4-slash23"),
        ("192.0.2.0/24", "v4-slash24"),
        ("192.0.2.0/25", "v4-slash25-lo"),
        ("192.0.2.16/28", "v4-slash28"),
        ("192.0.2.16/29", "v4-slash29"),
        ("192.0.2.18/31", "v4-slash31"),
        ("192.0.2.19/32", "v4-slash32"),
        ("192.0.2.128/25", "v4-slash25-hi"),
        ("192.0.2.128/25", "v4-slash25-hi-override"),
        ("198.51.100.0/24", "v4-doc2"),
        ("203.0.113.42/32", "v4-doc3-host"),
    ]
    .into_iter()
    .map(|(cidr, val)| (CidrPrefix::parse(cidr).unwrap(), val))
    .collect();

    let v6_entries: Vec<(CidrPrefix, &str)> = [
        ("::/0", "v6-default"),
        ("2000::/3", "v6-global"),
        ("2001:db8::/32", "v6-doc"),
        ("2001:db8:1::/48", "v6-site"),
        ("2001:db8:1:2::/64", "v6-sub64"),
        ("2001:db8:1:2::/65", "v6-sub65"),
        ("2001:db8:1:2::10/127", "v6-sub127"),
        ("2001:db8:1:2::11/128", "v6-host128"),
        ("2001:db8:1:2::/64", "v6-sub64-override"),
    ]
    .into_iter()
    .map(|(cidr, val)| (CidrPrefix::parse(cidr).unwrap(), val))
    .collect();

    // Non-Clone value type verifies the arena avoids cloning values during expansion.
    #[derive(Debug, PartialEq, Eq)]
    struct NonClone(&'static str);

    let v4_probes: Vec<IpAddr> = [
        "10.0.0.1",
        "127.0.0.1",
        "128.0.0.1",
        "192.0.0.1",
        "192.0.2.0",
        "192.0.2.15",
        "192.0.2.16",
        "192.0.2.17",
        "192.0.2.18",
        "192.0.2.19",
        "192.0.2.20",
        "192.0.2.25",
        "192.0.2.33",
        "192.0.2.127",
        "192.0.2.128",
        "192.0.2.255",
        "192.0.3.1",
        "198.51.100.5",
        "203.0.113.41",
        "203.0.113.42",
        "203.0.113.43",
    ]
    .into_iter()
    .map(|s| s.parse().unwrap())
    .collect();

    let v6_probes: Vec<IpAddr> = [
        "::1",
        "2000::1",
        "2001:db8::1",
        "2001:db8:1::1",
        "2001:db8:1:2::1",
        "2001:db8:1:2::10",
        "2001:db8:1:2::11",
        "2001:db8:1:2::12",
        "2001:db8:1:2:8000::1",
        "2001:db8:1:3::1",
        "3fff::1",
    ]
    .into_iter()
    .map(|s| s.parse().unwrap())
    .collect();

    // Forward (short-then-long) and reverse (long-then-short) insertion orders.
    // For reverse order, deduplicate keeping the later override value so the
    // reference matches overwrite-on-equal semantics deterministically.
    for reverse in [false, true] {
        let mut v4_table = PrefixTable::default();
        let mut v4_ref = v4_entries.clone();
        if reverse {
            // Apply unique prefixes in reverse order, preserving the final value for duplicate CIDRs.
            let mut ordered: Vec<(CidrPrefix, &str)> = Vec::new();
            for &(p, v) in v4_entries.iter().rev() {
                if !ordered.iter().any(|(ep, _)| *ep == p) {
                    ordered.push((p, v));
                }
            }
            v4_ref = ordered;
        }
        for &(p, v) in &v4_ref {
            v4_table.insert(p, NonClone(v));
        }
        for &ip in &v4_probes {
            assert_eq!(
                v4_table.longest_match(ip).map(|v| v.0),
                ref_lpm(&v4_ref, ip),
                "v4 mismatch for {ip} (reverse={reverse})"
            );
        }

        let mut v6_table = PrefixTable::default();
        let mut v6_ref = v6_entries.clone();
        if reverse {
            let mut ordered: Vec<(CidrPrefix, &str)> = Vec::new();
            for &(p, v) in v6_entries.iter().rev() {
                if !ordered.iter().any(|(ep, _)| *ep == p) {
                    ordered.push((p, v));
                }
            }
            v6_ref = ordered;
        }
        for &(p, v) in &v6_ref {
            v6_table.insert(p, NonClone(v));
        }
        for &ip in &v6_probes {
            assert_eq!(
                v6_table.longest_match(ip).map(|v| v.0),
                ref_lpm(&v6_ref, ip),
                "v6 mismatch for {ip} (reverse={reverse})"
            );
        }
    }

    // Empty table returns None without panicking.
    let empty = PrefixTable::<u32>::default();
    assert!(empty.longest_match("192.0.2.1".parse().unwrap()).is_none());
    assert!(
        empty
            .longest_match("2001:db8::1".parse().unwrap())
            .is_none()
    );
}

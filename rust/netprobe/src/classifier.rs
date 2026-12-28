//! Multi-signal passive asset classification engine (Phase 1, #7954).
//!
//! [`ClassifierEngine`] matches caller-supplied [`HostSignals`] against a
//! versioned JSON rule pack. Packet extraction is separate from live DPI.
//! Keep classification batches out of DiscoveryIngestor until core registers
//! the decoder in Phase 3.
//!
//! Core owns IEEE OUI lookup through `MacVendor`. See [`CaptureFlags`] for
//! the boundary between local processing and classification output.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt;
use std::net::IpAddr;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::census::MacAddress;

pub const ASSET_CLASSIFICATION_SCHEMA: &str = "serviceradar.netprobe.asset_classification.v1";
pub const DEFAULT_CACHE_CAPACITY: usize = 8192;
pub const DEFAULT_CACHE_TTL: Duration = Duration::from_secs(15 * 60);
pub const DEFAULT_REFRESH_INTERVAL: Duration = Duration::from_secs(60);
pub const MAX_OBSERVED_PROTOCOLS: usize = 32;
pub const MAX_EVIDENCE_SOURCES: usize = 16;
pub const DISAGREEMENT_CONFIDENCE_CAP: u8 = 65;

const BUNDLED_RULE_PACK_JSON: &str = include_str!("../data/asset_classification_rules.json");
const BUNDLED_RULE_PACK_SHA256: &str =
    "eeeef6b025f62b3cc08268f9c01acda8b2135b2a7b07ee2520fe9fd9070eae2b";
const MAX_RULE_COUNT: usize = 4096;

/// Orthogonal evidence families. Keeping one slot per family prevents repeated
/// packets of the same protocol from inflating classification confidence.
#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EvidenceFamily {
    OtIdentity,
    Snmp,
    RtspOnvif,
    IppJetdirect,
    SipSdp,
    Dhcp,
    Mdns,
    Ssdp,
    Nbns,
    Llmnr,
    L7Banner,
    TlsJa4,
    SshHassh,
    TcpP0f,
    L7Protocol,
}

impl EvidenceFamily {
    /// Authority tier used to break ties between independent signal families:
    /// hardware/protocol-identity families outrank generic stack or L7 signals.
    pub const fn authority_tier(self) -> u8 {
        match self {
            Self::OtIdentity => 5,
            Self::Snmp => 4,
            Self::RtspOnvif | Self::IppJetdirect | Self::SipSdp | Self::Dhcp | Self::Mdns => 3,
            Self::Ssdp | Self::Nbns | Self::Llmnr | Self::L7Banner => 2,
            Self::TlsJa4 | Self::SshHassh | Self::TcpP0f | Self::L7Protocol => 1,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::OtIdentity => "ot_identity",
            Self::Snmp => "snmp",
            Self::RtspOnvif => "rtsp_onvif",
            Self::IppJetdirect => "ipp_jetdirect",
            Self::SipSdp => "sip_sdp",
            Self::Dhcp => "dhcp",
            Self::Mdns => "mdns",
            Self::Ssdp => "ssdp",
            Self::Nbns => "nbns",
            Self::Llmnr => "llmnr",
            Self::L7Banner => "l7_banner",
            Self::TlsJa4 => "tls_ja4",
            Self::SshHassh => "ssh_hassh",
            Self::TcpP0f => "tcp_p0f",
            Self::L7Protocol => "l7_protocol",
        }
    }
}

/// All flags default to false. DHCP hostnames and vendor classes may be
/// present in local [`HostSignals`] regardless of these flags. The engine
/// requires the corresponding opt-in to cache or emit either string.
/// Packet extraction uses `http_uri` to allow IPP detection from the HTTP
/// request line alone. The URI is never included in classification output.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CaptureFlags {
    pub dhcp_hostname: bool,
    pub dhcp_vendor_class: bool,
    pub http_uri: bool,
    pub ot_serial: bool,
    pub opc_ua_url: bool,
    pub profinet_name_of_station: bool,
}

/// Canonical per-host anchor key. A locally administered (randomized) MAC MUST
/// never be placed in `AnchorKey::Mac`; callers pass the host's IP instead.
#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub enum AnchorKey {
    Mac([u8; 6]),
    Ip(IpAddr),
}

impl AnchorKey {
    pub fn from_mac_or_ip(mac: Option<MacAddress>, ip: Option<IpAddr>) -> Option<Self> {
        if let Some(mac) = mac
            && !mac.is_group()
            && !mac.is_locally_administered()
        {
            return Some(Self::Mac(mac.octets()));
        }
        ip.map(Self::Ip)
    }

    pub fn mac_string(self) -> Option<String> {
        match self {
            Self::Mac(octets) => Some(MacAddress::new(octets).to_string()),
            Self::Ip(_) => None,
        }
    }

    pub fn ip_string(self) -> Option<String> {
        match self {
            Self::Ip(ip) => Some(ip.to_string()),
            Self::Mac(_) => None,
        }
    }
}

/// Local input to [`ClassifierEngine::observe`]. See [`CaptureFlags`] before
/// handling identifying fields.
#[derive(Clone, Default, Eq, PartialEq)]
pub struct HostSignals {
    pub protocol: Option<String>,
    pub dhcp_prl_csv: Option<String>,
    pub dhcp_vendor_class: Option<String>,
    pub dhcp_hostname: Option<String>,
    pub ssdp_server: Option<String>,
    pub ssdp_target_type: Option<String>,
    pub nbns_roles: Vec<String>,
    pub llmnr_responder: bool,
    pub ipp_model_hint: ModelState,
    pub rtsp_server: Option<String>,
    pub onvif_types: Vec<String>,
    pub onvif_hardware: ModelState,
    pub sip_banner: Option<String>,
    pub sip_has_audio: bool,
    pub sip_has_video: bool,
    pub mdns_services: Vec<String>,
    pub mdns_model: Option<String>,
    pub p0f_os_family: Option<String>,
    pub ja4: Option<String>,
    pub hassh: Option<String>,
    pub recog_product: Option<String>,
    pub recog_version: Option<String>,
    pub recog_os_family: Option<String>,
    pub firmware_version: Option<String>,
    pub ot_role: Option<String>,
    pub ot_vendor_id: Option<u32>,
    pub ot_device_type: Option<String>,
    pub ot_family: Option<String>,
    pub ot_model_hint: ModelState,
}

impl fmt::Debug for HostSignals {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let redacted = |value: &Option<String>| value.as_ref().map(|_| "<redacted>");
        f.debug_struct("HostSignals")
            .field("protocol", &self.protocol)
            .field("dhcp_prl_csv", &self.dhcp_prl_csv)
            .field("dhcp_vendor_class", &redacted(&self.dhcp_vendor_class))
            .field("dhcp_hostname", &redacted(&self.dhcp_hostname))
            .field("ssdp_server", &self.ssdp_server)
            .field("ssdp_target_type", &self.ssdp_target_type)
            .field("nbns_roles", &self.nbns_roles)
            .field("llmnr_responder", &self.llmnr_responder)
            .field("ipp_model_hint", &self.ipp_model_hint)
            .field("rtsp_server", &self.rtsp_server)
            .field("onvif_types", &self.onvif_types)
            .field("onvif_hardware", &self.onvif_hardware)
            .field("sip_banner", &redacted(&self.sip_banner))
            .field("sip_has_audio", &self.sip_has_audio)
            .field("sip_has_video", &self.sip_has_video)
            .field("mdns_services", &self.mdns_services)
            .field("mdns_model", &self.mdns_model)
            .field("p0f_os_family", &self.p0f_os_family)
            .field("ja4", &self.ja4)
            .field("hassh", &self.hassh)
            .field("recog_product", &self.recog_product)
            .field("recog_version", &self.recog_version)
            .field("recog_os_family", &self.recog_os_family)
            .field("firmware_version", &self.firmware_version)
            .field("ot_role", &self.ot_role)
            .field("ot_vendor_id", &self.ot_vendor_id)
            .field("ot_device_type", &self.ot_device_type)
            .field("ot_family", &self.ot_family)
            .field("ot_model_hint", &self.ot_model_hint)
            .finish()
    }
}

#[derive(Clone, Debug, Deserialize)]
struct RawRulePack {
    schema_version: u32,
    pack_version: String,
    rules: Vec<ClassificationRule>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct ClassificationRule {
    pub id: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub family: EvidenceFamily,
    #[serde(default)]
    pub priority: i32,
    pub confidence: u8,
    #[serde(rename = "match")]
    pub matcher: RuleMatch,
    pub set: RuleOutcome,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct RuleMatch {
    #[serde(default)]
    pub dhcp_vendor_class_contains: Vec<String>,
    #[serde(default)]
    pub dhcp_prl_exact: Vec<String>,
    #[serde(default)]
    pub ssdp_target_contains: Vec<String>,
    #[serde(default)]
    pub ssdp_server_contains: Vec<String>,
    #[serde(default)]
    pub nbns_roles_contains: Vec<String>,
    #[serde(default)]
    pub onvif_types_contains: Vec<String>,
    #[serde(default)]
    pub rtsp_server_contains: Vec<String>,
    #[serde(default)]
    pub sip_banner_contains: Vec<String>,
    #[serde(default)]
    pub mdns_services_contains: Vec<String>,
    #[serde(default)]
    pub p0f_os_family_contains: Vec<String>,
    #[serde(default)]
    pub ja4_exact: Vec<String>,
    #[serde(default)]
    pub hassh_exact: Vec<String>,
    #[serde(default)]
    pub recog_product_contains: Vec<String>,
    #[serde(default)]
    pub protocols_contains: Vec<String>,
    #[serde(default)]
    pub ot_roles_contains: Vec<String>,
    #[serde(default)]
    pub ot_device_types_contains: Vec<String>,
    #[serde(default)]
    pub ot_families_contains: Vec<String>,
    #[serde(default)]
    pub ot_vendor_ids_exact: Vec<u32>,
}

impl RuleMatch {
    fn patterns_mut(&mut self) -> [&mut Vec<String>; 17] {
        [
            &mut self.dhcp_vendor_class_contains,
            &mut self.dhcp_prl_exact,
            &mut self.ssdp_target_contains,
            &mut self.ssdp_server_contains,
            &mut self.nbns_roles_contains,
            &mut self.onvif_types_contains,
            &mut self.rtsp_server_contains,
            &mut self.sip_banner_contains,
            &mut self.mdns_services_contains,
            &mut self.p0f_os_family_contains,
            &mut self.ja4_exact,
            &mut self.hassh_exact,
            &mut self.recog_product_contains,
            &mut self.protocols_contains,
            &mut self.ot_roles_contains,
            &mut self.ot_device_types_contains,
            &mut self.ot_families_contains,
        ]
    }

    /// Lowercase every pattern once at load so per-packet matching compares
    /// against pre-normalized text.
    fn normalize(&mut self) {
        for patterns in self.patterns_mut() {
            for pattern in patterns.iter_mut() {
                pattern.make_ascii_lowercase();
            }
        }
    }

    fn is_empty(&self) -> bool {
        self.dhcp_vendor_class_contains.is_empty()
            && self.dhcp_prl_exact.is_empty()
            && self.ssdp_target_contains.is_empty()
            && self.ssdp_server_contains.is_empty()
            && self.nbns_roles_contains.is_empty()
            && self.onvif_types_contains.is_empty()
            && self.rtsp_server_contains.is_empty()
            && self.sip_banner_contains.is_empty()
            && self.mdns_services_contains.is_empty()
            && self.p0f_os_family_contains.is_empty()
            && self.ja4_exact.is_empty()
            && self.hassh_exact.is_empty()
            && self.recog_product_contains.is_empty()
            && self.protocols_contains.is_empty()
            && self.ot_roles_contains.is_empty()
            && self.ot_device_types_contains.is_empty()
            && self.ot_families_contains.is_empty()
            && self.ot_vendor_ids_exact.is_empty()
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct RuleOutcome {
    pub asset_class: Option<String>,
    pub vendor_name: Option<String>,
    pub model: Option<String>,
    pub os_family: Option<String>,
    pub firmware_version: Option<String>,
    pub purdue_level: Option<u8>,
    pub role: Option<String>,
}

#[derive(Clone, Debug)]
pub struct RulePack {
    pub version: String,
    pub sha256: String,
    rules: Vec<ClassificationRule>,
}

impl RulePack {
    pub fn bundled() -> Result<Self> {
        Self::from_json(BUNDLED_RULE_PACK_JSON, BUNDLED_RULE_PACK_SHA256)
    }

    /// Load a rule pack only when its SHA-256 matches `expected_sha256`.
    pub fn from_json(raw: &str, expected_sha256: &str) -> Result<Self> {
        let sha256 = hex_lower(&Sha256::digest(raw.as_bytes()));
        if !sha256.eq_ignore_ascii_case(expected_sha256.trim()) {
            bail!("rule pack sha256 {sha256} does not match expected {expected_sha256}");
        }
        Self::parse(raw, sha256)
    }

    /// Load an operator-supplied rule pack JSON file without a pinned digest.
    /// Computes and records the SHA-256 and runs all structural validations.
    pub fn from_json_unchecked(raw: &str) -> Result<Self> {
        let sha256 = hex_lower(&Sha256::digest(raw.as_bytes()));
        Self::parse(raw, sha256)
    }

    fn parse(raw: &str, sha256: String) -> Result<Self> {
        let parsed: RawRulePack = serde_json::from_str(raw)?;
        if parsed.schema_version != 1 {
            bail!(
                "unsupported rule pack schema_version {}",
                parsed.schema_version
            );
        }
        if parsed.pack_version.trim().is_empty() {
            bail!("rule pack pack_version must not be empty");
        }
        if parsed.rules.len() > MAX_RULE_COUNT {
            bail!("rule pack exceeds maximum rule count {MAX_RULE_COUNT}");
        }
        let mut seen_ids = BTreeSet::new();
        for rule in &parsed.rules {
            if rule.id.trim().is_empty() {
                bail!("classification rule id must not be empty");
            }
            if !seen_ids.insert(rule.id.as_str()) {
                bail!("duplicate classification rule id {}", rule.id);
            }
            if rule.confidence > 100 {
                bail!(
                    "rule {} confidence {} exceeds 100",
                    rule.id,
                    rule.confidence
                );
            }
            if rule.matcher.is_empty() {
                bail!("rule {} match conditions must not be empty", rule.id);
            }
        }
        let mut rules = parsed.rules;
        for rule in &mut rules {
            rule.matcher.normalize();
        }
        rules.sort_by(|left, right| {
            right
                .priority
                .cmp(&left.priority)
                .then_with(|| left.id.cmp(&right.id))
        });

        Ok(Self {
            version: parsed.pack_version,
            sha256,
            rules,
        })
    }

    pub fn len(&self) -> usize {
        self.rules.len()
    }

    pub fn is_empty(&self) -> bool {
        self.rules.is_empty()
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ClassificationEvidence {
    pub family: String,
    pub rule_id: String,
    pub weight: u8,
    pub asset_class: Option<String>,
    pub vendor_name: Option<String>,
    pub disagreement: bool,
    pub observed_at_unix_nano: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct AssetClassificationObservation {
    pub interface_index: u32,
    pub mac: Option<String>,
    pub ip: Option<String>,
    pub asset_class: String,
    pub vendor_name: Option<String>,
    pub model: Option<String>,
    pub os_family: Option<String>,
    pub firmware_version: Option<String>,
    pub purdue_level: Option<u8>,
    pub role: Option<String>,
    pub confidence: u8,
    pub disagreement: bool,
    pub observed_protocols: Vec<String>,
    pub matched_rule_ids: Vec<String>,
    pub evidence_sources: Vec<ClassificationEvidence>,
    pub rule_pack_version: String,
    pub rule_pack_sha256: String,
    pub observed_at_unix_nano: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub captured_hostname: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub captured_vendor_class: Option<String>,
}

impl AssetClassificationObservation {
    pub fn digest(&self) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(self.asset_class.as_bytes());
        hasher.update([0]);
        hasher.update(self.vendor_name.as_deref().unwrap_or("").as_bytes());
        hasher.update([0]);
        hasher.update(self.model.as_deref().unwrap_or("").as_bytes());
        hasher.update([0]);
        hasher.update(self.os_family.as_deref().unwrap_or("").as_bytes());
        hasher.update([0]);
        hasher.update(self.firmware_version.as_deref().unwrap_or("").as_bytes());
        hasher.update([0]);
        hasher.update(self.role.as_deref().unwrap_or("").as_bytes());
        hasher.update([0]);
        hasher.update(self.captured_hostname.as_deref().unwrap_or("").as_bytes());
        hasher.update([0]);
        hasher.update(
            self.captured_vendor_class
                .as_deref()
                .unwrap_or("")
                .as_bytes(),
        );
        hasher.update([0]);
        hasher.update(self.rule_pack_version.as_bytes());
        hasher.update([0]);
        hasher.update(self.rule_pack_sha256.as_bytes());
        hasher.update([0]);
        hasher.update([
            u8::from(self.purdue_level.is_some()),
            self.purdue_level.unwrap_or(0),
            self.confidence,
            u8::from(self.disagreement),
        ]);
        for proto in &self.observed_protocols {
            hasher.update(proto.as_bytes());
            hasher.update(b",");
        }
        for rule_id in &self.matched_rule_ids {
            hasher.update(rule_id.as_bytes());
            hasher.update(b",");
        }
        hasher.finalize().into()
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct AssetClassificationBatch {
    pub schema: String,
    pub rule_pack_version: String,
    pub rule_pack_sha256: String,
    pub generated_at_unix_nano: i64,
    pub dropped_since_last: u32,
    pub observations: Vec<AssetClassificationObservation>,
}

impl AssetClassificationBatch {
    pub fn new(
        pack: &RulePack,
        observations: Vec<AssetClassificationObservation>,
        generated_at_unix_nano: i64,
        dropped_since_last: u32,
    ) -> Self {
        Self {
            schema: ASSET_CLASSIFICATION_SCHEMA.to_owned(),
            rule_pack_version: pack.version.clone(),
            rule_pack_sha256: pack.sha256.clone(),
            generated_at_unix_nano,
            dropped_since_last,
            observations,
        }
    }
}

type HostKey = (u32, AnchorKey);

/// Bounded map with TTL expiry by last observation time and capacity eviction
/// by least-recent access, each kept in its own ordered index so updates and
/// expiry avoid full-map scans and equal timestamps cannot reorder recency.
struct TimedLru<V> {
    capacity: usize,
    ttl_ns: i64,
    next_access: u64,
    entries: HashMap<HostKey, TimedEntry<V>>,
    by_last_seen: BTreeSet<(i64, HostKey)>,
    by_access: BTreeSet<(u64, HostKey)>,
}

struct TimedEntry<V> {
    last_seen: i64,
    access: u64,
    value: V,
}

const CORROBORATION_CEILING: u8 = 95;

impl<V: Default> TimedLru<V> {
    fn new(capacity: usize, ttl: Duration) -> Self {
        Self {
            capacity: capacity.max(1),
            ttl_ns: ttl.as_nanos().min(i64::MAX as u128) as i64,
            next_access: 0,
            entries: HashMap::new(),
            by_last_seen: BTreeSet::new(),
            by_access: BTreeSet::new(),
        }
    }

    fn remove(&mut self, key: &HostKey) {
        if let Some(entry) = self.entries.remove(key) {
            self.by_last_seen.remove(&(entry.last_seen, *key));
            self.by_access.remove(&(entry.access, *key));
        }
    }

    fn evict_expired(&mut self, now_unix_nano: i64) {
        while let Some(&(last_seen, key)) = self.by_last_seen.first() {
            if now_unix_nano.saturating_sub(last_seen) <= self.ttl_ns {
                break;
            }
            self.remove(&key);
        }
    }

    fn touch(&mut self, key: HostKey, now_unix_nano: i64) -> &mut V {
        self.evict_expired(now_unix_nano);
        if !self.entries.contains_key(&key)
            && self.entries.len() >= self.capacity
            && let Some(&(_, coldest)) = self.by_access.first()
        {
            self.remove(&coldest);
        }
        let access = self.next_access;
        self.next_access += 1;
        let slot = self.entries.entry(key).or_insert_with(|| TimedEntry {
            last_seen: now_unix_nano,
            access,
            value: V::default(),
        });
        if slot.access != access {
            self.by_access.remove(&(slot.access, key));
            slot.access = access;
        }
        self.by_access.insert((access, key));
        if now_unix_nano > slot.last_seen {
            self.by_last_seen.remove(&(slot.last_seen, key));
            slot.last_seen = now_unix_nano;
        }
        self.by_last_seen.insert((slot.last_seen, key));
        &mut slot.value
    }

    fn mark_accessed(&mut self, key: &HostKey) {
        let access = self.next_access;
        if let Some(entry) = self.entries.get_mut(key) {
            self.next_access += 1;
            self.by_access.remove(&(entry.access, *key));
            entry.access = access;
            self.by_access.insert((access, *key));
        }
    }

    fn get(&self, key: &HostKey) -> Option<(i64, &V)> {
        self.entries
            .get(key)
            .map(|entry| (entry.last_seen, &entry.value))
    }

    fn len(&self) -> usize {
        self.entries.len()
    }
}

/// See [`HostSignalCache::record`] for how hints survive rule changes.
struct FamilyState {
    rule_index: Option<usize>,
    observed_at_unix_nano: i64,
    hints: FamilyHints,
}

/// Only a unique model can be published. Distinct names (ignoring ASCII
/// case) or an overlength model make the result ambiguous.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub enum ModelState {
    #[default]
    Unseen,
    Unique(String),
    Conflict,
}

impl ModelState {
    pub fn add(&mut self, candidate: &str) {
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            return;
        }
        match self {
            Self::Unseen => *self = Self::Unique(trimmed.to_owned()),
            Self::Unique(held) if held.eq_ignore_ascii_case(trimmed) => {}
            Self::Unique(_) => *self = Self::Conflict,
            Self::Conflict => {}
        }
    }

    pub fn merge(&mut self, other: &ModelState) {
        match other {
            Self::Unseen => {}
            Self::Unique(model) => self.add(model),
            Self::Conflict => *self = Self::Conflict,
        }
    }
}

#[derive(Default)]
struct FamilyHints {
    packet_models: ModelState,
    rule_models: ModelState,
    firmware_version: Option<String>,
}

impl FamilyHints {
    fn merge_models(&mut self, signals: &HostSignals, rule_models: &ModelState) {
        self.rule_models.merge(rule_models);
        self.packet_models.merge(&signals.onvif_hardware);
        self.packet_models.merge(&signals.ipp_model_hint);
        self.packet_models.merge(&signals.ot_model_hint);
        if let Some(model) = signals.mdns_model.as_deref() {
            self.packet_models.add(model);
        }
    }

    fn merge_from(&mut self, signals: &HostSignals, rule_models: &ModelState) {
        self.merge_models(signals, rule_models);
        if self.firmware_version.is_none()
            && let Some(fw) = signals.firmware_version.as_deref()
            && !fw.trim().is_empty()
        {
            self.firmware_version = Some(fw.trim().to_owned());
        }
    }
}

#[derive(Default)]
struct CachedHost {
    families: BTreeMap<EvidenceFamily, FamilyState>,
    observed_protocols: BTreeSet<String>,
    captured_hostname: Option<String>,
    captured_vendor_class: Option<String>,
}

/// Bounded per-host signal cache with TTL expiration and coldest-entry eviction.
pub struct HostSignalCache {
    hosts: TimedLru<CachedHost>,
}

impl HostSignalCache {
    pub fn new(capacity: usize, ttl: Duration) -> Self {
        Self {
            hosts: TimedLru::new(capacity, ttl),
        }
    }

    /// Record `signals` for one family. `rule_index` is the position of the
    /// strongest matching rule in the pack (lower is stronger) and
    /// `rule_models` the models declared by every matching rule of that family.
    /// A family slot keeps its stronger rule when weaker traffic of that family
    /// arrives. Merge model hints unless both rules specify different asset
    /// classes. Firmware stays with the retained rule. An unmatched mDNS
    /// announcement can supplement hints only when it names no service.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn record(
        &mut self,
        interface_index: u32,
        anchor: AnchorKey,
        family: EvidenceFamily,
        signals: HostSignals,
        rule_index: Option<usize>,
        rule_models: &ModelState,
        rules: &[ClassificationRule],
        observed_at_unix_nano: i64,
        capture_flags: CaptureFlags,
    ) {
        let class_of = |index: Option<usize>| {
            index
                .and_then(|idx| rules.get(idx))
                .map(|rule| rule.set.asset_class.as_deref())
        };
        let host = self
            .hosts
            .touch((interface_index, anchor), observed_at_unix_nano);
        if let Some(proto) = &signals.protocol
            && host.observed_protocols.len() < MAX_OBSERVED_PROTOCOLS
        {
            host.observed_protocols.insert(proto.to_ascii_lowercase());
        }
        if capture_flags.dhcp_hostname
            && let Some(hostname) = signals.dhcp_hostname.as_deref()
        {
            host.captured_hostname = Some(hostname.to_owned());
        }
        if capture_flags.dhcp_vendor_class
            && let Some(vclass) = signals.dhcp_vendor_class.as_deref()
        {
            host.captured_vendor_class = Some(vclass.to_owned());
        }

        // One slot per orthogonal family: repeated traffic never duplicates
        // entries or inflates confidence, and never downgrades stronger evidence.
        if rule_index.is_none()
            && (family != EvidenceFamily::Mdns || !signals.mdns_services.is_empty())
        {
            return;
        }
        match host.families.get_mut(&family) {
            Some(existing) if existing.rule_index == rule_index => {
                existing.observed_at_unix_nano = observed_at_unix_nano;
                existing.hints.merge_from(&signals, rule_models);
            }
            Some(existing) if rule_index.is_none() => {
                existing.hints.merge_from(&signals, rule_models);
            }
            Some(existing)
                if class_of(existing.rule_index)
                    .zip(class_of(rule_index))
                    .is_some_and(|(held, new)| held.is_none() || new.is_none() || held == new) =>
            {
                if rule_index < existing.rule_index {
                    existing.rule_index = rule_index;
                    existing.observed_at_unix_nano = observed_at_unix_nano;
                    existing.hints.firmware_version = None;
                    existing.hints.merge_from(&signals, rule_models);
                } else {
                    existing.hints.merge_models(&signals, rule_models);
                }
            }
            Some(existing)
                if existing
                    .rule_index
                    .is_some_and(|held| rule_index.is_some_and(|new| new > held)) => {}
            previous => {
                let mut hints = match previous {
                    Some(unmatched) if unmatched.rule_index.is_none() => {
                        std::mem::take(&mut unmatched.hints)
                    }
                    _ => FamilyHints::default(),
                };
                hints.merge_from(&signals, rule_models);
                host.families.insert(
                    family,
                    FamilyState {
                        rule_index,
                        observed_at_unix_nano,
                        hints,
                    },
                );
            }
        }
    }

    pub fn evict_expired(&mut self, now_unix_nano: i64) {
        self.hosts.evict_expired(now_unix_nano);
    }

    pub fn len(&self) -> usize {
        self.hosts.len()
    }

    pub fn is_empty(&self) -> bool {
        self.hosts.len() == 0
    }
}

/// Returns true only when a passive observation is eligible to emit a companion
/// on-segment presence sighting for unmanaged host discovery (Phase 3, Task 3.2).
///
/// Requires explicit opt-in (`allow_passive_host_creation`), an L2 broadcast or
/// multicast frame (unicast OT responses such as Modbus FC 43/14 stay
/// enrichment-only), on-segment `SegmentScope` verification (`!off_segment`), an
/// anchorable non-randomized source MAC, and a usable bound IP (if present).
pub fn should_emit_companion_presence(
    allow_passive_host_creation: bool,
    is_l2_broadcast_or_multicast: bool,
    off_segment: bool,
    mac: Option<MacAddress>,
    ip: Option<IpAddr>,
) -> bool {
    if !allow_passive_host_creation || !is_l2_broadcast_or_multicast || off_segment {
        return false;
    }
    let Some(mac) = mac else {
        return false;
    };
    if mac.is_group() || mac.is_locally_administered() {
        return false;
    }
    if let Some(ip) = ip
        && (ip.is_unspecified() || ip.is_loopback())
    {
        return false;
    }
    true
}

/// Evaluates a versioned `RulePack` over a `HostSignalCache`.
pub struct ClassifierEngine {
    pack: Arc<RulePack>,
    cache: HostSignalCache,
    capture_flags: CaptureFlags,
}

impl ClassifierEngine {
    pub fn new(
        pack: Arc<RulePack>,
        capacity: usize,
        ttl: Duration,
        capture_flags: CaptureFlags,
    ) -> Self {
        Self {
            pack,
            cache: HostSignalCache::new(capacity, ttl),
            capture_flags,
        }
    }

    pub fn pack(&self) -> &RulePack {
        &self.pack
    }

    pub fn cache_len(&self) -> usize {
        self.cache.len()
    }

    pub fn observe(
        &mut self,
        interface_index: u32,
        anchor: AnchorKey,
        family: EvidenceFamily,
        signals: HostSignals,
        observed_at_unix_nano: i64,
    ) -> Option<AssetClassificationObservation> {
        let mut rule_index = None;
        let mut rule_models = ModelState::default();
        for (index, rule) in self.pack.rules.iter().enumerate() {
            if rule.enabled && rule.family == family && rule_matches(rule, &signals) {
                rule_index.get_or_insert(index);
                if let Some(model) = rule.set.model.as_deref() {
                    rule_models.add(model);
                }
            }
        }
        self.cache.record(
            interface_index,
            anchor,
            family,
            signals,
            rule_index,
            &rule_models,
            &self.pack.rules,
            observed_at_unix_nano,
            self.capture_flags,
        );
        self.classify(interface_index, anchor)
    }

    pub fn classify(
        &mut self,
        interface_index: u32,
        anchor: AnchorKey,
    ) -> Option<AssetClassificationObservation> {
        let key = (interface_index, anchor);
        self.cache.hosts.mark_accessed(&key);
        let (last_seen_ns, host) = self.cache.hosts.get(&key)?;
        let mut family_matches: Vec<(&ClassificationRule, i64)> = Vec::new();

        for state in host.families.values() {
            if let Some(rule) = state.rule_index.and_then(|idx| self.pack.rules.get(idx)) {
                family_matches.push((rule, state.observed_at_unix_nano));
            }
        }

        if family_matches.is_empty() {
            return None;
        }

        family_matches.sort_by(|(left, _), (right, _)| {
            right
                .family
                .authority_tier()
                .cmp(&left.family.authority_tier())
                .then_with(|| right.confidence.cmp(&left.confidence))
                .then_with(|| right.priority.cmp(&left.priority))
                .then_with(|| left.id.cmp(&right.id))
        });

        let (winner, _) = family_matches[0];
        let asset_class = winner
            .set
            .asset_class
            .clone()
            .unwrap_or_else(|| "unknown".to_owned());
        // Supplemental attributes come only from evidence compatible with the
        // winning class; conflicting evidence still feeds the disagreement cap.
        let compatible: Vec<&ClassificationRule> = family_matches
            .iter()
            .map(|(rule, _)| *rule)
            .filter(|rule| {
                rule.set
                    .asset_class
                    .as_deref()
                    .is_none_or(|class| class == asset_class)
            })
            .collect();
        let vendor_name = compatible
            .iter()
            .find_map(|rule| rule.set.vendor_name.clone());
        let os_family = compatible
            .iter()
            .find_map(|rule| rule.set.os_family.clone());
        let role = compatible.iter().find_map(|rule| rule.set.role.clone());
        let purdue_level = compatible.iter().find_map(|rule| rule.set.purdue_level);

        // Model ambiguity rule: omit `model` whenever any retained evidence or
        // matching rule names more than one distinct model; otherwise emit only
        // a model reported by evidence compatible with the winning class.
        let compatible_hints: Vec<&FamilyHints> = compatible
            .iter()
            .filter_map(|rule| host.families.get(&rule.family).map(|state| &state.hints))
            .collect();
        let mut all_models = ModelState::default();
        for state in host.families.values() {
            all_models.merge(&state.hints.packet_models);
            all_models.merge(&state.hints.rule_models);
        }
        let model = if all_models == ModelState::Conflict {
            None
        } else {
            let mut compatible_models = ModelState::default();
            for hints in &compatible_hints {
                compatible_models.merge(&hints.packet_models);
            }
            for rule in &compatible {
                compatible_models.add(rule.set.model.as_deref().unwrap_or(""));
            }
            match compatible_models {
                ModelState::Unique(model) => Some(model),
                _ => None,
            }
        };

        let disagreement = has_disagreement(&family_matches, &asset_class, vendor_name.as_deref());
        let mut confidence = winner.confidence;
        if family_matches
            .iter()
            .skip(1)
            .any(|(rule, _)| rule.set.asset_class.as_deref() == Some(asset_class.as_str()))
            && confidence < CORROBORATION_CEILING
        {
            confidence = confidence.saturating_add(5).min(CORROBORATION_CEILING);
        }
        if disagreement {
            confidence = confidence.min(DISAGREEMENT_CONFIDENCE_CAP);
        }

        let mut matched_rule_ids: Vec<String> = Vec::new();
        let mut evidence_sources: Vec<ClassificationEvidence> = Vec::new();
        for (rule, ts) in family_matches.iter().take(MAX_EVIDENCE_SOURCES) {
            matched_rule_ids.push(rule.id.clone());
            let entry_disagrees = rule
                .set
                .asset_class
                .as_deref()
                .is_some_and(|c| c != asset_class)
                || rule.set.vendor_name.as_deref().is_some_and(|v| {
                    vendor_name
                        .as_deref()
                        .is_some_and(|w| !w.eq_ignore_ascii_case(v))
                });
            evidence_sources.push(ClassificationEvidence {
                family: rule.family.as_str().to_owned(),
                rule_id: rule.id.clone(),
                weight: rule.confidence,
                asset_class: rule.set.asset_class.clone(),
                vendor_name: rule.set.vendor_name.clone(),
                disagreement: entry_disagrees,
                observed_at_unix_nano: *ts,
            });
        }

        Some(AssetClassificationObservation {
            interface_index,
            mac: anchor.mac_string(),
            ip: anchor.ip_string(),
            asset_class,
            vendor_name,
            model,
            os_family,
            firmware_version: compatible_hints
                .iter()
                .find_map(|hints| hints.firmware_version.clone())
                .or_else(|| winner.set.firmware_version.clone()),
            purdue_level,
            role,
            confidence,
            disagreement,
            observed_protocols: host.observed_protocols.iter().cloned().collect(),
            matched_rule_ids,
            evidence_sources,
            rule_pack_version: self.pack.version.clone(),
            rule_pack_sha256: self.pack.sha256.clone(),
            observed_at_unix_nano: last_seen_ns,
            captured_hostname: self
                .capture_flags
                .dhcp_hostname
                .then(|| host.captured_hostname.clone())
                .flatten(),
            captured_vendor_class: self
                .capture_flags
                .dhcp_vendor_class
                .then(|| host.captured_vendor_class.clone())
                .flatten(),
        })
    }
}

/// Suppresses duplicate unchanged observations per `(interface_index, anchor)`
/// within `refresh_interval`, emitting immediately when classification changes.
/// Entries are bounded and expire on the same capacity/TTL policy as
/// `HostSignalCache`.
pub struct ClassificationCoalescer {
    refresh_interval_ns: i64,
    last_sent: TimedLru<Option<([u8; 32], i64)>>,
}

impl ClassificationCoalescer {
    pub fn new(refresh_interval: Duration, capacity: usize, ttl: Duration) -> Self {
        Self {
            refresh_interval_ns: refresh_interval.as_nanos().min(i64::MAX as u128) as i64,
            last_sent: TimedLru::new(capacity, ttl),
        }
    }

    pub fn len(&self) -> usize {
        self.last_sent.len()
    }

    pub fn is_empty(&self) -> bool {
        self.last_sent.len() == 0
    }

    pub fn should_emit(
        &mut self,
        anchor: AnchorKey,
        observation: &AssetClassificationObservation,
    ) -> bool {
        let digest = observation.digest();
        let now = observation.observed_at_unix_nano;
        let refresh_interval_ns = self.refresh_interval_ns;
        let last = self
            .last_sent
            .touch((observation.interface_index, anchor), now);
        if let Some((prev_digest, prev_ts)) = *last
            && prev_digest == digest
            && now.saturating_sub(prev_ts) < refresh_interval_ns
        {
            return false;
        }
        *last = Some((digest, now));
        true
    }
}

fn has_disagreement(
    matches: &[(&ClassificationRule, i64)],
    winning_class: &str,
    winning_vendor: Option<&str>,
) -> bool {
    matches.iter().skip(1).any(|(rule, _)| {
        let high_authority = rule.family.authority_tier() >= 2;
        if !high_authority {
            return false;
        }
        let class_conflict = rule
            .set
            .asset_class
            .as_deref()
            .is_some_and(|candidate| candidate != winning_class);
        let vendor_conflict = rule.set.vendor_name.as_deref().is_some_and(|candidate| {
            winning_vendor.is_some_and(|winner| !winner.eq_ignore_ascii_case(candidate))
        });
        class_conflict || vendor_conflict
    })
}

fn rule_matches(rule: &ClassificationRule, signals: &HostSignals) -> bool {
    let m = &rule.matcher;
    let check_substr = |value: Option<&str>, patterns: &[String]| {
        patterns.is_empty() || contains_any_substr(value, patterns)
    };
    let check_exact = |value: Option<&str>, patterns: &[String]| {
        patterns.is_empty() || exact_any(value, patterns)
    };
    let check_list = |values: &[String], patterns: &[String]| {
        patterns.is_empty() || list_contains_any(values, patterns)
    };
    let check_u32 = |value: Option<u32>, expected: &[u32]| {
        expected.is_empty() || value.is_some_and(|v| expected.contains(&v))
    };

    check_substr(
        signals.dhcp_vendor_class.as_deref(),
        &m.dhcp_vendor_class_contains,
    ) && check_exact(signals.dhcp_prl_csv.as_deref(), &m.dhcp_prl_exact)
        && check_substr(signals.ssdp_target_type.as_deref(), &m.ssdp_target_contains)
        && check_substr(signals.ssdp_server.as_deref(), &m.ssdp_server_contains)
        && check_list(&signals.nbns_roles, &m.nbns_roles_contains)
        && check_list(&signals.onvif_types, &m.onvif_types_contains)
        && check_substr(signals.rtsp_server.as_deref(), &m.rtsp_server_contains)
        && check_substr(signals.sip_banner.as_deref(), &m.sip_banner_contains)
        && check_list(&signals.mdns_services, &m.mdns_services_contains)
        && check_substr(signals.p0f_os_family.as_deref(), &m.p0f_os_family_contains)
        && check_exact(signals.ja4.as_deref(), &m.ja4_exact)
        && check_exact(signals.hassh.as_deref(), &m.hassh_exact)
        && check_substr(signals.recog_product.as_deref(), &m.recog_product_contains)
        && check_substr(signals.protocol.as_deref(), &m.protocols_contains)
        && check_substr(signals.ot_role.as_deref(), &m.ot_roles_contains)
        && check_substr(
            signals.ot_device_type.as_deref(),
            &m.ot_device_types_contains,
        )
        && check_substr(signals.ot_family.as_deref(), &m.ot_families_contains)
        && check_u32(signals.ot_vendor_id, &m.ot_vendor_ids_exact)
}

fn contains_any_substr(value: Option<&str>, patterns: &[String]) -> bool {
    let Some(value) = value.filter(|_| !patterns.is_empty()) else {
        return false;
    };
    contains_lowered(value, patterns)
}

fn contains_lowered(value: &str, patterns: &[String]) -> bool {
    let lower = value.to_ascii_lowercase();
    patterns
        .iter()
        .any(|pat| !pat.is_empty() && lower.contains(pat.as_str()))
}

fn exact_any(value: Option<&str>, patterns: &[String]) -> bool {
    let Some(value) = value else {
        return false;
    };
    patterns.iter().any(|pat| value.eq_ignore_ascii_case(pat))
}

fn list_contains_any(values: &[String], patterns: &[String]) -> bool {
    !patterns.is_empty() && values.iter().any(|value| contains_lowered(value, patterns))
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn default_true() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn companion_presence_enforces_dire_safe_broadcast_and_mac_gates() {
        let burned_in = MacAddress::new([0x00, 0x00, 0x5e, 0x00, 0x53, 0x21]);
        let randomized = MacAddress::new([0x02, 0x00, 0x5e, 0x00, 0x53, 0x23]);
        let usable_ip: IpAddr = "192.0.2.50".parse().unwrap();
        let unspecified: IpAddr = "0.0.0.0".parse().unwrap();
        let loopback: IpAddr = "127.0.0.1".parse().unwrap();

        // Default off
        assert!(!should_emit_companion_presence(
            false,
            true,
            false,
            Some(burned_in),
            Some(usable_ip),
        ));
        // Unicast OT response stays enrichment-only even when opted in
        assert!(!should_emit_companion_presence(
            true,
            false,
            false,
            Some(burned_in),
            Some(usable_ip),
        ));
        // Off-segment routed frame denied
        assert!(!should_emit_companion_presence(
            true,
            true,
            true,
            Some(burned_in),
            Some(usable_ip),
        ));
        // Randomized MAC denied even with a valid IP
        assert!(!should_emit_companion_presence(
            true,
            true,
            false,
            Some(randomized),
            Some(usable_ip),
        ));
        // Missing MAC denied (no alias-IP substitute)
        assert!(!should_emit_companion_presence(
            true,
            true,
            false,
            None,
            Some(usable_ip),
        ));
        // Unspecified / loopback IPs denied
        assert!(!should_emit_companion_presence(
            true,
            true,
            false,
            Some(burned_in),
            Some(unspecified),
        ));
        assert!(!should_emit_companion_presence(
            true,
            true,
            false,
            Some(burned_in),
            Some(loopback),
        ));
        // Eligible on-segment broadcast/multicast with burned-in MAC and usable IP passes
        assert!(should_emit_companion_presence(
            true,
            true,
            false,
            Some(burned_in),
            Some(usable_ip),
        ));
    }

    fn test_engine(capture_flags: CaptureFlags) -> ClassifierEngine {
        let pack = Arc::new(RulePack::bundled().expect("bundled rule pack validates"));
        ClassifierEngine::new(pack, 4, Duration::from_secs(60), capture_flags)
    }

    #[test]
    fn fuses_dhcp_ssdp_ipp_rtsp_sip_mdns_and_p0f_without_leaking_raw_dhcp() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::from_mac_or_ip(
            Some(MacAddress::new([0x00, 0x00, 0x5e, 0x00, 0x53, 0x10])),
            Some("192.0.2.10".parse().unwrap()),
        )
        .unwrap();

        let obs = engine
            .observe(
                2,
                anchor,
                EvidenceFamily::Dhcp,
                HostSignals {
                    protocol: Some("dhcp".to_owned()),
                    dhcp_vendor_class: Some("Yealink T54W Example".to_owned()),
                    dhcp_hostname: Some("desk-phone.example.com".to_owned()),
                    ..Default::default()
                },
                1_000,
            )
            .expect("DHCP rule matches");
        assert_eq!(obs.asset_class, "voip_phone");
        assert_eq!(obs.vendor_name.as_deref(), Some("Yealink"));
        assert!(obs.captured_hostname.is_none());
        assert!(obs.captured_vendor_class.is_none());
        assert!(!format!("{obs:?}").contains("desk-phone.example.com"));
        assert!(!format!("{obs:?}").contains("Yealink T54W Example"));

        let obs = engine
            .observe(
                2,
                anchor,
                EvidenceFamily::SipSdp,
                HostSignals {
                    protocol: Some("sip".to_owned()),
                    sip_banner: Some("Yealink SIP-T54W 96.86.0.70".to_owned()),
                    sip_has_audio: true,
                    ..Default::default()
                },
                2_000,
            )
            .expect("corroborating SIP rule matches");
        assert_eq!(obs.asset_class, "voip_phone");
        assert!(!obs.disagreement);
        assert!(obs.confidence >= 90);
        assert_eq!(obs.observed_protocols, vec!["dhcp", "sip"]);

        let batch = AssetClassificationBatch::new(engine.pack(), vec![obs], 3_000, 0);
        let json = serde_json::to_string(&batch).expect("serializes");
        let round_trip: AssetClassificationBatch =
            serde_json::from_str(&json).expect("deserializes");
        assert_eq!(
            round_trip.schema,
            "serviceradar.netprobe.asset_classification.v1"
        );
        assert_eq!(
            round_trip.rule_pack_sha256,
            "eeeef6b025f62b3cc08268f9c01acda8b2135b2a7b07ee2520fe9fd9070eae2b"
        );
    }

    #[test]
    fn repeated_packets_in_one_family_do_not_inflate_confidence() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.20".parse().unwrap());
        let first = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::L7Banner,
                HostSignals {
                    protocol: Some("tcp".to_owned()),
                    recog_product: Some("OpenSSH_9.6".to_owned()),
                    ..Default::default()
                },
                100,
            )
            .unwrap();
        let mut last = first.clone();
        for tick in 1..=500 {
            last = engine
                .observe(
                    1,
                    anchor,
                    EvidenceFamily::L7Banner,
                    HostSignals {
                        protocol: Some("tcp".to_owned()),
                        recog_product: Some("OpenSSH_9.6".to_owned()),
                        ..Default::default()
                    },
                    100 + tick,
                )
                .unwrap();
        }
        assert_eq!(last.confidence, first.confidence);
        assert_eq!(last.evidence_sources.len(), 1);
    }

    #[test]
    fn disagreement_caps_confidence_and_omits_conflicting_models() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Mac([0x00, 0x00, 0x5e, 0x00, 0x53, 0x22]);

        engine.observe(
            1,
            anchor,
            EvidenceFamily::IppJetdirect,
            HostSignals {
                protocol: Some("ipp".to_owned()),
                ipp_model_hint: ModelState::Unique("Model-A".to_owned()),
                ..Default::default()
            },
            1_000,
        );
        let obs = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("onvif".to_owned()),
                    onvif_types: vec!["NetworkVideoTransmitter".to_owned()],
                    onvif_hardware: ModelState::Unique("Model-B".to_owned()),
                    ..Default::default()
                },
                2_000,
            )
            .unwrap();

        assert!(obs.disagreement);
        assert!(obs.confidence <= 65);
        assert_eq!(obs.model, None);
        assert_eq!(obs.evidence_sources.len(), 2);
        assert!(obs.evidence_sources.iter().any(|e| e.disagreement));
    }

    #[test]
    fn randomized_mac_never_keys_mac_anchor_and_lru_cache_evicts_coldest() {
        let ip: IpAddr = "192.0.2.33".parse().unwrap();
        assert_eq!(
            AnchorKey::from_mac_or_ip(
                Some(MacAddress::new([0x02, 0x00, 0x5e, 0x00, 0x53, 0x33])),
                Some(ip),
            ),
            Some(AnchorKey::Ip(ip))
        );

        let mut engine = test_engine(CaptureFlags::default());
        for idx in 1..=6u8 {
            engine.observe(
                1,
                AnchorKey::Ip(format!("192.0.2.{idx}").parse().unwrap()),
                EvidenceFamily::L7Banner,
                HostSignals {
                    recog_product: Some("OpenSSH_9.6".to_owned()),
                    ..Default::default()
                },
                i64::from(idx) * 1_000,
            );
        }
        assert_eq!(engine.cache_len(), 4);
        for idx in 1..=2u8 {
            let cold = AnchorKey::Ip(format!("192.0.2.{idx}").parse().unwrap());
            assert!(engine.classify(1, cold).is_none());
        }
        for idx in 3..=6u8 {
            let warm = AnchorKey::Ip(format!("192.0.2.{idx}").parse().unwrap());
            assert!(engine.classify(1, warm).is_some());
        }
    }

    #[test]
    fn same_timestamp_access_order_decides_lru_eviction() {
        let mut engine = test_engine(CaptureFlags::default());
        let ssh = || HostSignals {
            recog_product: Some("OpenSSH_9.6".to_owned()),
            ..Default::default()
        };
        let ip = |idx: u8| AnchorKey::Ip(format!("192.0.2.{idx}").parse().unwrap());
        for idx in 1..=4u8 {
            engine.observe(1, ip(idx), EvidenceFamily::L7Banner, ssh(), 5);
        }
        engine.observe(1, ip(1), EvidenceFamily::L7Banner, ssh(), 5);
        engine.observe(1, ip(5), EvidenceFamily::L7Banner, ssh(), 5);
        assert!(engine.classify(1, ip(1)).is_some());
        assert!(engine.classify(1, ip(2)).is_none());

        let obs = engine.classify(1, ip(1)).unwrap();
        let mut coalescer =
            ClassificationCoalescer::new(Duration::from_secs(60), 2, DEFAULT_CACHE_TTL);
        let a = AnchorKey::Ip("198.51.100.1".parse().unwrap());
        let b = AnchorKey::Ip("198.51.100.2".parse().unwrap());
        let c = AnchorKey::Ip("198.51.100.3".parse().unwrap());
        assert!(coalescer.should_emit(a, &obs));
        assert!(coalescer.should_emit(b, &obs));
        assert!(!coalescer.should_emit(a, &obs));
        assert!(coalescer.should_emit(c, &obs));
        assert!(!coalescer.should_emit(a, &obs));
        assert!(coalescer.should_emit(b, &obs));
    }

    #[test]
    fn classification_reads_refresh_lru_recency() {
        let pack = Arc::new(RulePack::bundled().expect("bundled rule pack validates"));
        let mut engine =
            ClassifierEngine::new(pack, 2, Duration::from_secs(60), CaptureFlags::default());
        let ssh = || HostSignals {
            recog_product: Some("OpenSSH_9.6".to_owned()),
            ..Default::default()
        };
        let ip = |idx: u8| AnchorKey::Ip(format!("192.0.2.{idx}").parse().unwrap());
        engine.observe(1, ip(1), EvidenceFamily::L7Banner, ssh(), 1);
        engine.observe(1, ip(2), EvidenceFamily::L7Banner, ssh(), 2);
        assert!(engine.classify(1, ip(1)).is_some());
        engine.observe(1, ip(3), EvidenceFamily::L7Banner, ssh(), 3);
        assert!(engine.classify(1, ip(2)).is_none());
        let retained = engine
            .classify(1, ip(1))
            .expect("recently read host retained");
        assert_eq!(retained.observed_at_unix_nano, 1);
    }

    #[test]
    fn corroboration_never_lowers_a_confidence_above_the_bonus_ceiling() {
        let raw = r#"{"schema_version":1,"pack_version":"test","rules":[
            {"id":"dhcp-certain-printer","family":"dhcp","priority":10,"confidence":100,
             "match":{"dhcp_vendor_class_contains":["exampleprinter"]},
             "set":{"asset_class":"printer"}},
            {"id":"ssdp-printer","family":"ssdp","priority":5,"confidence":70,
             "match":{"ssdp_target_contains":["Printer:"]},
             "set":{"asset_class":"printer"}}
        ]}"#;
        let pack = Arc::new(RulePack::parse(raw, String::new()).expect("valid pack"));
        let mut engine =
            ClassifierEngine::new(pack, 4, Duration::from_secs(60), CaptureFlags::default());
        let printer = AnchorKey::Ip("192.0.2.92".parse().unwrap());
        engine.observe(
            1,
            printer,
            EvidenceFamily::Dhcp,
            HostSignals {
                dhcp_vendor_class: Some("ExamplePrinter".to_owned()),
                ..Default::default()
            },
            1,
        );
        let corroborated = engine
            .observe(
                1,
                printer,
                EvidenceFamily::Ssdp,
                HostSignals {
                    ssdp_target_type: Some("urn:schemas-upnp-org:device:Printer:1".to_owned()),
                    ..Default::default()
                },
                2,
            )
            .expect("both rules match");
        assert_eq!(corroborated.matched_rule_ids.len(), 2);
        assert_eq!(corroborated.confidence, 100);
    }

    #[test]
    fn mixed_case_rule_patterns_match_case_insensitively() {
        let raw = r#"{"schema_version":1,"pack_version":"test","rules":[
            {"id":"axis-vendor","family":"dhcp","priority":10,"confidence":70,
             "match":{"dhcp_vendor_class_contains":["AxIs"]},
             "set":{"asset_class":"ip_camera"}},
            {"id":"axis-mdns","family":"mdns","priority":10,"confidence":70,
             "match":{"mdns_services_contains":["_AXIS-Video._tcp"]},
             "set":{"asset_class":"ip_camera"}}]}"#;
        let pack = Arc::new(RulePack::parse(raw, String::new()).expect("valid pack"));
        let mut engine =
            ClassifierEngine::new(pack, 4, Duration::from_secs(60), CaptureFlags::default());
        let dhcp = engine.observe(
            1,
            AnchorKey::Ip("192.0.2.89".parse().unwrap()),
            EvidenceFamily::Dhcp,
            HostSignals {
                dhcp_vendor_class: Some("aXiS-Camera".to_owned()),
                ..Default::default()
            },
            1,
        );
        assert_eq!(dhcp.expect("vendor class matches").asset_class, "ip_camera");
        let mdns = engine.observe(
            1,
            AnchorKey::Ip("192.0.2.88".parse().unwrap()),
            EvidenceFamily::Mdns,
            HostSignals {
                mdns_services: vec!["_axis-video._TCP".to_owned()],
                ..Default::default()
            },
            1,
        );
        assert_eq!(mdns.expect("service matches").asset_class, "ip_camera");
        let other = engine.observe(
            1,
            AnchorKey::Ip("192.0.2.87".parse().unwrap()),
            EvidenceFamily::Dhcp,
            HostSignals {
                dhcp_vendor_class: Some("ExampleVendor".to_owned()),
                ..Default::default()
            },
            1,
        );
        assert!(other.is_none());
    }

    #[test]
    fn same_family_rules_naming_different_models_omit_model() {
        let mut rules: Vec<String> = (0..8)
            .map(|idx| {
                format!(
                    r#"{{"id":"ipp-model-a-{idx}","family":"ipp_jetdirect","priority":{},"confidence":80,
                     "match":{{"protocols_contains":["ipp"]}},
                     "set":{{"asset_class":"printer","model":"model-a"}}}}"#,
                    20 - idx
                )
            })
            .collect();
        rules[0] = rules[0].replace("model-a\"", "Model-A\"");
        rules.push(
            r#"{"id":"ipp-model-b","family":"ipp_jetdirect","priority":5,"confidence":70,
             "match":{"protocols_contains":["ipp"]},
             "set":{"asset_class":"printer","model":"Model-B"}}"#
                .to_owned(),
        );
        let raw = format!(
            r#"{{"schema_version":1,"pack_version":"test","rules":[{}]}}"#,
            rules.join(",")
        );
        let pack = Arc::new(RulePack::parse(&raw, String::new()).expect("valid pack"));
        let mut engine =
            ClassifierEngine::new(pack, 4, Duration::from_secs(60), CaptureFlags::default());
        let obs = engine
            .observe(
                1,
                AnchorKey::Ip("192.0.2.93".parse().unwrap()),
                EvidenceFamily::IppJetdirect,
                HostSignals {
                    protocol: Some("ipp".to_owned()),
                    ..Default::default()
                },
                1,
            )
            .expect("printer rule matches");
        assert_eq!(obs.matched_rule_ids, vec!["ipp-model-a-0"]);
        assert_eq!(obs.model, None);
    }

    #[test]
    fn same_class_rules_seen_in_separate_packets_omit_conflicting_models() {
        let raw = r#"{"schema_version":1,"pack_version":"test","rules":[
            {"id":"ipp-model-a","family":"ipp_jetdirect","priority":20,"confidence":80,
             "match":{"protocols_contains":["ipp"]},
             "set":{"asset_class":"printer","model":"Model-A"}},
            {"id":"jetdirect-model-b","family":"ipp_jetdirect","priority":10,"confidence":70,
             "match":{"protocols_contains":["jetdirect"]},
             "set":{"asset_class":"printer","model":"Model-B"}},
            {"id":"jetdirect-camera","family":"ipp_jetdirect","priority":5,"confidence":60,
             "match":{"protocols_contains":["onvifcam"]},
             "set":{"asset_class":"ip_camera","model":"Cam-C"}}]}"#;
        let pack = Arc::new(RulePack::parse(raw, String::new()).expect("valid pack"));
        let packet = |protocol: &str| HostSignals {
            protocol: Some(protocol.to_owned()),
            ..Default::default()
        };
        for ipp_first in [true, false] {
            let mut engine = ClassifierEngine::new(
                pack.clone(),
                4,
                Duration::from_secs(60),
                CaptureFlags::default(),
            );
            let anchor = AnchorKey::Ip("192.0.2.94".parse().unwrap());
            let order = if ipp_first {
                ["ipp", "jetdirect"]
            } else {
                ["jetdirect", "ipp"]
            };
            let mut last = None;
            for (tick, protocol) in order.into_iter().enumerate() {
                last = engine.observe(
                    1,
                    anchor,
                    EvidenceFamily::IppJetdirect,
                    packet(protocol),
                    tick as i64 + 1,
                );
            }
            let obs = last.expect("printer classified");
            assert_eq!(
                obs.matched_rule_ids,
                vec!["ipp-model-a"],
                "ipp_first={ipp_first}"
            );
            assert_eq!(obs.confidence, 80);
            assert_eq!(obs.model, None, "ipp_first={ipp_first}");
        }

        for camera_first in [true, false] {
            let mut engine = ClassifierEngine::new(
                pack.clone(),
                4,
                Duration::from_secs(60),
                CaptureFlags::default(),
            );
            let anchor = AnchorKey::Ip("192.0.2.92".parse().unwrap());
            let order = if camera_first {
                ["onvifcam", "ipp"]
            } else {
                ["ipp", "onvifcam"]
            };
            let mut last = None;
            for (tick, protocol) in order.into_iter().enumerate() {
                last = engine.observe(
                    1,
                    anchor,
                    EvidenceFamily::IppJetdirect,
                    packet(protocol),
                    tick as i64 + 1,
                );
            }
            let obs = last.expect("printer classified");
            assert_eq!(obs.asset_class, "printer");
            assert_eq!(
                obs.model.as_deref(),
                Some("Model-A"),
                "camera_first={camera_first}"
            );
        }
    }

    #[test]
    fn ambiguous_pjl_model_omits_a_cached_printer_model_in_either_order() {
        let known = || HostSignals {
            protocol: Some("jetdirect".to_owned()),
            ipp_model_hint: ModelState::Unique("Laser-A".to_owned()),
            ..Default::default()
        };
        let overlength = || {
            let model = format!("@PJL INFO ID\r\n\"{}\"\r\n", "L".repeat(130));
            let obs = crate::dpi::ipp::parse_ipp_or_jetdirect(model.as_bytes(), false)
                .expect("PJL parses");
            HostSignals {
                protocol: Some("jetdirect".to_owned()),
                ipp_model_hint: obs.model_hint,
                ..Default::default()
            }
        };
        for known_first in [true, false] {
            let mut engine = test_engine(CaptureFlags::default());
            let anchor = AnchorKey::Ip("192.0.2.95".parse().unwrap());
            let order = if known_first {
                [known(), overlength()]
            } else {
                [overlength(), known()]
            };
            let mut last = None;
            for (tick, signals) in order.into_iter().enumerate() {
                last = engine.observe(
                    1,
                    anchor,
                    EvidenceFamily::IppJetdirect,
                    signals,
                    tick as i64 + 1,
                );
            }
            let obs = last.expect("printer classified");
            assert_eq!(obs.asset_class, "printer");
            assert_eq!(obs.model, None, "known_first={known_first}");
        }
    }

    #[test]
    fn unmatched_onvif_display_never_erases_a_printer_model() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.97".parse().unwrap());
        engine.observe(
            1,
            anchor,
            EvidenceFamily::IppJetdirect,
            HostSignals {
                protocol: Some("jetdirect".to_owned()),
                ipp_model_hint: ModelState::Unique("Laser-A".to_owned()),
                ..Default::default()
            },
            1,
        );
        let obs = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("onvif".to_owned()),
                    onvif_types: vec!["NetworkVideoDisplay".to_owned()],
                    onvif_hardware: ModelState::Unique("Display-B".to_owned()),
                    ..Default::default()
                },
                2,
            )
            .expect("printer still classified");
        assert_eq!(obs.asset_class, "printer");
        assert_eq!(obs.model.as_deref(), Some("Laser-A"));
    }

    #[test]
    fn unmatched_onvif_display_hardware_is_never_lent_to_a_recorder() {
        let display = || HostSignals {
            protocol: Some("onvif".to_owned()),
            onvif_types: vec!["NetworkVideoDisplay".to_owned()],
            onvif_hardware: ModelState::Unique("Display-A".to_owned()),
            ..Default::default()
        };
        let storage = || HostSignals {
            protocol: Some("onvif".to_owned()),
            onvif_types: vec!["NetworkVideoStorage".to_owned()],
            ..Default::default()
        };
        for display_first in [true, false] {
            let mut engine = test_engine(CaptureFlags::default());
            let anchor = AnchorKey::Ip("192.0.2.96".parse().unwrap());
            let order = if display_first {
                [display(), storage()]
            } else {
                [storage(), display()]
            };
            for (tick, signals) in order.into_iter().enumerate() {
                engine.observe(
                    1,
                    anchor,
                    EvidenceFamily::RtspOnvif,
                    signals,
                    tick as i64 + 1,
                );
            }
            let obs = engine.classify(1, anchor).expect("recorder classified");
            assert_eq!(obs.asset_class, "nvr", "display_first={display_first}");
            assert_eq!(obs.model, None, "display_first={display_first}");
        }
    }

    #[test]
    fn split_mdns_service_and_model_announcements_combine_in_either_order() {
        let ptr = || HostSignals {
            protocol: Some("mdns".to_owned()),
            mdns_services: vec!["_ipp._tcp".to_owned()],
            ..Default::default()
        };
        let txt = || HostSignals {
            protocol: Some("mdns".to_owned()),
            mdns_model: Some("ExampleLaser 4000".to_owned()),
            ..Default::default()
        };
        for ptr_first in [true, false] {
            let mut engine = test_engine(CaptureFlags::default());
            let anchor = AnchorKey::Ip("192.0.2.94".parse().unwrap());
            let order = if ptr_first {
                [ptr(), txt()]
            } else {
                [txt(), ptr()]
            };
            let mut last = None;
            for (tick, signals) in order.into_iter().enumerate() {
                last = engine.observe(1, anchor, EvidenceFamily::Mdns, signals, tick as i64 + 1);
            }
            let obs = last.expect("printer service classified");
            assert_eq!(obs.asset_class, "printer", "ptr_first={ptr_first}");
            assert_eq!(
                obs.model.as_deref(),
                Some("ExampleLaser 4000"),
                "ptr_first={ptr_first}"
            );
        }
    }

    #[test]
    fn unmatched_mdns_service_announcement_never_lends_its_model() {
        let ipp = || HostSignals {
            protocol: Some("mdns".to_owned()),
            mdns_services: vec!["_ipp._tcp".to_owned()],
            ..Default::default()
        };
        let airplay = || HostSignals {
            protocol: Some("mdns".to_owned()),
            mdns_services: vec!["_airplay._tcp".to_owned()],
            mdns_model: Some("ExampleSpeaker 2".to_owned()),
            ..Default::default()
        };
        for ipp_first in [true, false] {
            let mut engine = test_engine(CaptureFlags::default());
            let anchor = AnchorKey::Ip("192.0.2.91".parse().unwrap());
            let order = if ipp_first {
                [ipp(), airplay()]
            } else {
                [airplay(), ipp()]
            };
            for (tick, signals) in order.into_iter().enumerate() {
                engine.observe(1, anchor, EvidenceFamily::Mdns, signals, tick as i64 + 1);
            }
            let obs = engine
                .classify(1, anchor)
                .expect("printer service classified");
            assert_eq!(obs.asset_class, "printer", "ipp_first={ipp_first}");
            assert_eq!(obs.model, None, "ipp_first={ipp_first}");
        }
    }

    #[test]
    fn firmware_stays_with_the_stronger_same_class_rule() {
        let raw = r#"{"schema_version":1,"pack_version":"test","rules":[
            {"id":"ipp-printer","family":"ipp_jetdirect","priority":20,"confidence":80,
             "match":{"protocols_contains":["ipp"]},
             "set":{"asset_class":"printer"}},
            {"id":"jetdirect-printer","family":"ipp_jetdirect","priority":10,"confidence":70,
             "match":{"protocols_contains":["jetdirect"]},
             "set":{"asset_class":"printer"}}]}"#;
        let pack = Arc::new(RulePack::parse(raw, String::new()).expect("valid pack"));
        let packet = |protocol: &str, firmware: &str| HostSignals {
            protocol: Some(protocol.to_owned()),
            firmware_version: Some(firmware.to_owned()),
            ..Default::default()
        };
        for weaker_first in [true, false] {
            let mut engine = ClassifierEngine::new(
                pack.clone(),
                4,
                Duration::from_secs(60),
                CaptureFlags::default(),
            );
            let anchor = AnchorKey::Ip("192.0.2.90".parse().unwrap());
            let order = if weaker_first {
                [packet("jetdirect", "1.0"), packet("ipp", "2.0")]
            } else {
                [packet("ipp", "2.0"), packet("jetdirect", "1.0")]
            };
            for (tick, signals) in order.into_iter().enumerate() {
                engine.observe(
                    1,
                    anchor,
                    EvidenceFamily::IppJetdirect,
                    signals,
                    tick as i64 + 1,
                );
            }
            let obs = engine.classify(1, anchor).expect("printer classified");
            assert_eq!(obs.matched_rule_ids, vec!["ipp-printer"]);
            assert_eq!(
                obs.firmware_version.as_deref(),
                Some("2.0"),
                "weaker_first={weaker_first}"
            );
        }
    }

    #[test]
    fn refreshed_host_survives_eviction_and_ttl_expires_idle_hosts() {
        let mut engine = test_engine(CaptureFlags::default());
        let ssh = || HostSignals {
            recog_product: Some("OpenSSH_9.6".to_owned()),
            ..Default::default()
        };
        let ip = |idx: u8| AnchorKey::Ip(format!("192.0.2.{idx}").parse().unwrap());
        for idx in 1..=4u8 {
            engine.observe(1, ip(idx), EvidenceFamily::L7Banner, ssh(), i64::from(idx));
        }
        engine.observe(1, ip(1), EvidenceFamily::L7Banner, ssh(), 10);
        engine.observe(1, ip(5), EvidenceFamily::L7Banner, ssh(), 11);
        assert!(engine.classify(1, ip(1)).is_some());
        assert!(engine.classify(1, ip(2)).is_none());

        let past_ttl = 11 + 61_000_000_000;
        engine.observe(1, ip(6), EvidenceFamily::L7Banner, ssh(), past_ttl);
        assert_eq!(engine.cache_len(), 1);
        assert!(engine.classify(1, ip(1)).is_none());
    }

    #[test]
    fn weaker_traffic_in_a_family_keeps_the_stronger_rule() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.50".parse().unwrap());
        let nvr = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("onvif".to_owned()),
                    onvif_types: vec!["NetworkVideoStorage".to_owned()],
                    ..Default::default()
                },
                1_000,
            )
            .unwrap();
        assert_eq!(nvr.asset_class, "nvr");
        let after_rtsp = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("rtsp".to_owned()),
                    ..Default::default()
                },
                2_000,
            )
            .unwrap();
        assert_eq!(after_rtsp.asset_class, "nvr");
        assert_eq!(after_rtsp.matched_rule_ids, vec!["onvif-nvs-nvr"]);

        let pbx = AnchorKey::Ip("192.0.2.51".parse().unwrap());
        engine.observe(
            1,
            pbx,
            EvidenceFamily::SipSdp,
            HostSignals {
                protocol: Some("sip".to_owned()),
                sip_banner: Some("Asterisk PBX 20".to_owned()),
                ..Default::default()
            },
            1_000,
        );
        let after_plain_sip = engine
            .observe(
                1,
                pbx,
                EvidenceFamily::SipSdp,
                HostSignals {
                    protocol: Some("sip".to_owned()),
                    ..Default::default()
                },
                2_000,
            )
            .unwrap();
        assert_eq!(after_plain_sip.asset_class, "pbx");
    }

    #[test]
    fn coalescer_refreshes_on_latest_host_activity_not_winning_evidence_time() {
        let pack = Arc::new(RulePack::bundled().expect("bundled rule pack validates"));
        let mut engine =
            ClassifierEngine::new(pack, 4, Duration::from_secs(3600), CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.60".parse().unwrap());
        let mut coalescer =
            ClassificationCoalescer::new(Duration::from_secs(60), 4, DEFAULT_CACHE_TTL);
        let dhcp = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::Dhcp,
                HostSignals {
                    protocol: Some("dhcp".to_owned()),
                    dhcp_vendor_class: Some("Yealink".to_owned()),
                    ..Default::default()
                },
                0,
            )
            .unwrap();
        assert!(coalescer.should_emit(anchor, &dhcp));
        let sip = || HostSignals {
            protocol: Some("sip".to_owned()),
            sip_banner: Some("Yealink SIP-T54W".to_owned()),
            ..Default::default()
        };
        let first_sip = engine
            .observe(1, anchor, EvidenceFamily::SipSdp, sip(), 1_000_000_000)
            .unwrap();
        assert!(coalescer.should_emit(anchor, &first_sip));
        assert_eq!(first_sip.matched_rule_ids[0], "dhcp-vclass-yealink-phone");

        let mid_sip = engine
            .observe(1, anchor, EvidenceFamily::SipSdp, sip(), 30_000_000_000)
            .unwrap();
        assert_eq!(mid_sip.digest(), first_sip.digest());
        assert!(!coalescer.should_emit(anchor, &mid_sip));

        let later_sip = engine
            .observe(1, anchor, EvidenceFamily::SipSdp, sip(), 61_000_000_000)
            .unwrap();
        assert_eq!(later_sip.digest(), first_sip.digest());
        assert_eq!(later_sip.matched_rule_ids, first_sip.matched_rule_ids);
        assert_eq!(later_sip.observed_at_unix_nano, 61_000_000_000);
        assert!(coalescer.should_emit(anchor, &later_sip));
    }

    #[test]
    fn winning_class_does_not_borrow_vendor_from_conflicting_evidence() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.80".parse().unwrap());
        engine.observe(
            1,
            anchor,
            EvidenceFamily::Dhcp,
            HostSignals {
                protocol: Some("dhcp".to_owned()),
                dhcp_vendor_class: Some("Yealink".to_owned()),
                ..Default::default()
            },
            1,
        );
        let obs = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("onvif".to_owned()),
                    onvif_types: vec!["NetworkVideoTransmitter".to_owned()],
                    ..Default::default()
                },
                2,
            )
            .unwrap();
        assert_eq!(obs.asset_class, "ip_camera");
        assert_eq!(obs.vendor_name, None);
        assert!(obs.disagreement);
        assert!(obs.confidence <= 65);
    }

    #[test]
    fn bannerless_sip_alone_is_not_classified() {
        let mut engine = test_engine(CaptureFlags::default());
        let proxy = AnchorKey::Ip("192.0.2.97".parse().unwrap());
        assert!(
            engine
                .observe(
                    1,
                    proxy,
                    EvidenceFamily::SipSdp,
                    HostSignals {
                        protocol: Some("sip".to_owned()),
                        ..Default::default()
                    },
                    1,
                )
                .is_none()
        );
    }

    #[test]
    fn rtsp_media_server_without_onvif_evidence_is_not_classified() {
        let mut engine = test_engine(CaptureFlags::default());
        let media_server = AnchorKey::Ip("192.0.2.98".parse().unwrap());
        assert!(
            engine
                .observe(
                    1,
                    media_server,
                    EvidenceFamily::RtspOnvif,
                    HostSignals {
                        protocol: Some("rtsp".to_owned()),
                        rtsp_server: Some("ExampleMediaServer/1.0".to_owned()),
                        ..Default::default()
                    },
                    1,
                )
                .is_none()
        );
    }

    #[test]
    fn family_hints_follow_the_retained_onvif_evidence_in_either_order() {
        let storage = || HostSignals {
            protocol: Some("onvif".to_owned()),
            onvif_types: vec!["NetworkVideoStorage".to_owned()],
            onvif_hardware: ModelState::Unique("NVR-A".to_owned()),
            ..Default::default()
        };
        let transmitter = || HostSignals {
            protocol: Some("onvif".to_owned()),
            onvif_types: vec!["NetworkVideoTransmitter".to_owned()],
            onvif_hardware: ModelState::Unique("CAM-1".to_owned()),
            ..Default::default()
        };
        for (first, second) in [(storage(), transmitter()), (transmitter(), storage())] {
            let mut engine = test_engine(CaptureFlags::default());
            let anchor = AnchorKey::Ip("192.0.2.98".parse().unwrap());
            engine.observe(1, anchor, EvidenceFamily::RtspOnvif, first, 1);
            let obs = engine
                .observe(1, anchor, EvidenceFamily::RtspOnvif, second, 2)
                .unwrap();
            assert_eq!(obs.asset_class, "nvr");
            assert_eq!(obs.model.as_deref(), Some("NVR-A"));
        }
    }

    #[test]
    fn incompatible_evidence_lends_no_packet_model_or_firmware() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.95".parse().unwrap());
        engine.observe(
            1,
            anchor,
            EvidenceFamily::IppJetdirect,
            HostSignals {
                protocol: Some("jetdirect".to_owned()),
                ipp_model_hint: ModelState::Unique("ExampleLaser".to_owned()),
                firmware_version: Some("1.0".to_owned()),
                ..Default::default()
            },
            1,
        );
        let obs = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("onvif".to_owned()),
                    onvif_types: vec!["NetworkVideoTransmitter".to_owned()],
                    ..Default::default()
                },
                2,
            )
            .unwrap();
        assert_eq!(obs.asset_class, "ip_camera");
        assert_eq!(obs.model, None);
        assert_eq!(obs.firmware_version, None);
    }

    #[test]
    fn conflicting_hardware_scopes_in_one_announcement_omit_model() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.96".parse().unwrap());
        let obs = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::RtspOnvif,
                HostSignals {
                    protocol: Some("onvif".to_owned()),
                    onvif_types: vec!["NetworkVideoTransmitter".to_owned()],
                    onvif_hardware: ModelState::Conflict,
                    ..Default::default()
                },
                1,
            )
            .unwrap();
        assert_eq!(obs.asset_class, "ip_camera");
        assert_eq!(obs.model, None);
    }

    #[test]
    fn model_is_omitted_when_rule_and_packet_models_disagree() {
        let raw = r#"{"schema_version":1,"pack_version":"test","rules":[
            {"id":"ipp-model-a","family":"ipp_jetdirect","priority":10,"confidence":80,
             "match":{"protocols_contains":["jetdirect"]},
             "set":{"asset_class":"printer","model":"Model-A"}},
            {"id":"ssdp-model-c","family":"ssdp","priority":5,"confidence":70,
             "match":{"ssdp_target_contains":["Printer:"]},
             "set":{"asset_class":"printer","model":"Model-C"}}
        ]}"#;
        let pack = Arc::new(RulePack::parse(raw, String::new()).expect("valid pack"));
        let mut engine =
            ClassifierEngine::new(pack, 4, Duration::from_secs(60), CaptureFlags::default());
        let printer = AnchorKey::Ip("192.0.2.90".parse().unwrap());
        let only_rule = engine
            .observe(
                1,
                printer,
                EvidenceFamily::IppJetdirect,
                HostSignals {
                    protocol: Some("jetdirect".to_owned()),
                    ..Default::default()
                },
                1,
            )
            .unwrap();
        assert_eq!(only_rule.model.as_deref(), Some("Model-A"));

        let hint_conflict = engine
            .observe(
                1,
                printer,
                EvidenceFamily::IppJetdirect,
                HostSignals {
                    protocol: Some("jetdirect".to_owned()),
                    ipp_model_hint: ModelState::Unique("Model-B".to_owned()),
                    ..Default::default()
                },
                2,
            )
            .unwrap();
        assert_eq!(hint_conflict.model, None);

        let other = AnchorKey::Ip("192.0.2.91".parse().unwrap());
        engine.observe(
            1,
            other,
            EvidenceFamily::IppJetdirect,
            HostSignals {
                protocol: Some("jetdirect".to_owned()),
                ..Default::default()
            },
            1,
        );
        let rule_conflict = engine
            .observe(
                1,
                other,
                EvidenceFamily::Ssdp,
                HostSignals {
                    protocol: Some("ssdp".to_owned()),
                    ssdp_target_type: Some("urn:schemas-upnp-org:device:Printer:1".to_owned()),
                    ..Default::default()
                },
                2,
            )
            .unwrap();
        assert_eq!(rule_conflict.model, None);
    }

    #[test]
    fn coalescer_emits_when_captured_hostname_changes_and_stays_bounded() {
        let mut engine = test_engine(CaptureFlags {
            dhcp_hostname: true,
            ..Default::default()
        });
        let anchor = AnchorKey::Ip("192.0.2.70".parse().unwrap());
        let mut coalescer =
            ClassificationCoalescer::new(Duration::from_secs(60), 2, DEFAULT_CACHE_TTL);
        let dhcp = |hostname: &str| HostSignals {
            protocol: Some("dhcp".to_owned()),
            dhcp_vendor_class: Some("Brother HL".to_owned()),
            dhcp_hostname: Some(hostname.to_owned()),
            ..Default::default()
        };
        let first = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::Dhcp,
                dhcp("host01.example.com"),
                1,
            )
            .unwrap();
        assert!(coalescer.should_emit(anchor, &first));
        let renamed = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::Dhcp,
                dhcp("host02.example.com"),
                2,
            )
            .unwrap();
        assert!(coalescer.should_emit(anchor, &renamed));

        for idx in 1..=5u8 {
            let other = AnchorKey::Ip(format!("198.51.100.{idx}").parse().unwrap());
            let mut obs = renamed.clone();
            obs.observed_at_unix_nano = 10 + i64::from(idx);
            coalescer.should_emit(other, &obs);
        }
        assert_eq!(coalescer.len(), 2);
    }

    #[test]
    fn host_signals_debug_redacts_dhcp_identity() {
        let signals = HostSignals {
            dhcp_vendor_class: Some("vendor-secret".to_owned()),
            dhcp_hostname: Some("host01.example.com".to_owned()),
            sip_banner: Some("ExamplePhone".to_owned()),
            ..Default::default()
        };
        let debug = format!("{signals:?}");
        assert!(!debug.contains("vendor-secret"));
        assert!(!debug.contains("host01.example.com"));
        assert!(!debug.contains("ExamplePhone"));
        assert!(debug.contains("<redacted>"));
    }

    #[test]
    fn bundled_pack_is_pinned_and_tampered_content_is_rejected() {
        let pack = RulePack::bundled().expect("bundled pack matches pinned digest");
        assert_eq!(
            pack.sha256,
            "eeeef6b025f62b3cc08268f9c01acda8b2135b2a7b07ee2520fe9fd9070eae2b"
        );
        let tampered =
            BUNDLED_RULE_PACK_JSON.replacen("\"confidence\": 85", "\"confidence\": 99", 1);
        assert_ne!(tampered, BUNDLED_RULE_PACK_JSON);
        assert!(RulePack::from_json(&tampered, BUNDLED_RULE_PACK_SHA256).is_err());
        assert!(RulePack::from_json(BUNDLED_RULE_PACK_JSON, &"0".repeat(64)).is_err());
    }

    #[test]
    fn capture_flags_and_coalescer_and_pack_validation() {
        let mut engine = test_engine(CaptureFlags {
            dhcp_hostname: true,
            dhcp_vendor_class: true,
            http_uri: false,
            ..Default::default()
        });
        let anchor = AnchorKey::Ip("192.0.2.40".parse().unwrap());
        let obs = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::Dhcp,
                HostSignals {
                    protocol: Some("dhcp".to_owned()),
                    dhcp_vendor_class: Some("Brother HL".to_owned()),
                    dhcp_hostname: Some("printer.example.com".to_owned()),
                    ..Default::default()
                },
                1_000_000_000,
            )
            .unwrap();
        assert_eq!(
            obs.captured_hostname.as_deref(),
            Some("printer.example.com")
        );
        assert_eq!(obs.captured_vendor_class.as_deref(), Some("Brother HL"));

        let mut coalescer =
            ClassificationCoalescer::new(Duration::from_secs(60), 16, DEFAULT_CACHE_TTL);
        assert!(coalescer.should_emit(anchor, &obs));
        assert!(!coalescer.should_emit(anchor, &obs));
        let mut later = obs.clone();
        later.observed_at_unix_nano += 61_000_000_000;
        assert!(coalescer.should_emit(anchor, &later));

        let bad_pack = r#"{"schema_version":99,"pack_version":"1","rules":[]}"#;
        assert!(RulePack::parse(bad_pack, String::new()).is_err());
    }

    #[test]
    fn classifies_ot_identity_roles_and_purdue_levels() {
        let mut engine = test_engine(CaptureFlags::default());

        let plc = AnchorKey::Ip("192.0.2.101".parse().unwrap());
        let obs = engine
            .observe(
                1,
                plc,
                EvidenceFamily::OtIdentity,
                HostSignals {
                    protocol: Some("modbus_tcp".to_owned()),
                    ot_role: Some("server".to_owned()),
                    ot_model_hint: ModelState::Unique("ExamplePLC-900".to_owned()),
                    firmware_version: Some("4.2.1".to_owned()),
                    ..Default::default()
                },
                100,
            )
            .expect("modbus server classifies");
        assert_eq!(obs.asset_class, "plc");
        assert_eq!(obs.purdue_level, Some(1));
        assert_eq!(obs.model.as_deref(), Some("ExamplePLC-900"));
        assert_eq!(obs.firmware_version.as_deref(), Some("4.2.1"));

        // Client role on the same protocol must classify as SCADA Level 2, not PLC Level 1.
        let scada = AnchorKey::Ip("192.0.2.102".parse().unwrap());
        let obs = engine
            .observe(
                1,
                scada,
                EvidenceFamily::OtIdentity,
                HostSignals {
                    protocol: Some("modbus_tcp".to_owned()),
                    ot_role: Some("client".to_owned()),
                    ..Default::default()
                },
                200,
            )
            .expect("modbus client classifies");
        assert_eq!(obs.asset_class, "scada_server");
        assert_eq!(obs.purdue_level, Some(2));

        // S7 family overrides generic role with vendor Siemens.
        let s7 = AnchorKey::Ip("192.0.2.103".parse().unwrap());
        let obs = engine
            .observe(
                1,
                s7,
                EvidenceFamily::OtIdentity,
                HostSignals {
                    protocol: Some("s7comm".to_owned()),
                    ot_family: Some("S7-1500".to_owned()),
                    firmware_version: Some("V2.9.4".to_owned()),
                    ..Default::default()
                },
                300,
            )
            .expect("s7comm PLC classifies");
        assert_eq!(obs.asset_class, "plc");
        assert_eq!(obs.vendor_name.as_deref(), Some("Siemens"));
        assert_eq!(obs.purdue_level, Some(1));

        // VFD drive -> Level 0.
        let vfd = AnchorKey::Ip("192.0.2.104".parse().unwrap());
        let obs = engine
            .observe(
                1,
                vfd,
                EvidenceFamily::OtIdentity,
                HostSignals {
                    protocol: Some("ethernet_ip_cip".to_owned()),
                    ot_device_type: Some("vfd_drive".to_owned()),
                    ..Default::default()
                },
                400,
            )
            .expect("VFD drive classifies");
        assert_eq!(obs.asset_class, "vfd_drive");
        assert_eq!(obs.purdue_level, Some(0));

        // OPC UA client -> historian Level 3.
        let hist = AnchorKey::Ip("192.0.2.105".parse().unwrap());
        let obs = engine
            .observe(
                1,
                hist,
                EvidenceFamily::OtIdentity,
                HostSignals {
                    protocol: Some("opc_ua".to_owned()),
                    ot_role: Some("client".to_owned()),
                    ..Default::default()
                },
                500,
            )
            .expect("OPC UA client classifies");
        assert_eq!(obs.asset_class, "historian");
        assert_eq!(obs.purdue_level, Some(3));
    }
}

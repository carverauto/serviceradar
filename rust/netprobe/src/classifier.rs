//! Multi-signal passive asset classification engine (Phase 1, #7954).
//!
//! Fuses orthogonal evidence families observed locally on the wire (DHCPv4/v6
//! Options 55/60/12/61, SSDP/UPnP, NBNS, LLMNR, IPP/JetDirect, RTSP/ONVIF,
//! SIP/SDP, mDNS, p0f, TLS JA4/JA4S, SSH HASSH, Recog, and observed L7
//! protocols) against a versioned, license-clean JSON rule pack.
//!
//! IEEE OUI lookup is intentionally delegated to core `MacVendor` (Q4); this
//! crate ships no duplicate OUI table. Raw sensitive tokens (DHCP Option 12
//! hostnames, Option 60 vendor class strings, NBNS names) stay inside process
//! memory unless explicit `CaptureFlags` opt-in bits are enabled.

use std::collections::{BTreeMap, BTreeSet, HashMap};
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

/// Explicit opt-in flags mirroring `VisibilityProfile.dpi.capture.*`.
/// Default is strictly false for every identifying field.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CaptureFlags {
    pub dhcp_hostname: bool,
    pub dhcp_vendor_class: bool,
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

/// Normalized signal delivered into `HostSignalCache` by Phase 1 dissectors
/// or existing fingerprint modules.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct HostSignals {
    pub protocol: Option<String>,
    pub dhcp_prl_csv: Option<String>,
    pub dhcp_vendor_class: Option<String>,
    pub dhcp_hostname: Option<String>,
    pub ssdp_server: Option<String>,
    pub ssdp_target_type: Option<String>,
    pub nbns_roles: Vec<String>,
    pub llmnr_responder: bool,
    pub ipp_model_hint: Option<String>,
    pub rtsp_server: Option<String>,
    pub onvif_types: Vec<String>,
    pub onvif_hardware: Option<String>,
    pub onvif_model_name: Option<String>,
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
}

impl RuleMatch {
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
        Self::from_json(BUNDLED_RULE_PACK_JSON)
    }

    pub fn from_json(raw: &str) -> Result<Self> {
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
        rules.sort_by(|left, right| {
            right
                .priority
                .cmp(&left.priority)
                .then_with(|| left.id.cmp(&right.id))
        });

        let digest = Sha256::digest(raw.as_bytes());
        let sha256 = hex_lower(&digest);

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
        hasher.update([0, self.confidence, u8::from(self.disagreement)]);
        for proto in &self.observed_protocols {
            hasher.update(proto.as_bytes());
            hasher.update([b',']);
        }
        for rule_id in &self.matched_rule_ids {
            hasher.update(rule_id.as_bytes());
            hasher.update([b',']);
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

#[derive(Clone, Debug)]
struct FamilyState {
    signals: HostSignals,
    observed_at_unix_nano: i64,
}

#[derive(Clone, Debug)]
struct CachedHost {
    families: BTreeMap<EvidenceFamily, FamilyState>,
    observed_protocols: BTreeSet<String>,
    models: BTreeSet<String>,
    firmware_version: Option<String>,
    captured_hostname: Option<String>,
    captured_vendor_class: Option<String>,
    last_seen_ns: i64,
}

impl Default for CachedHost {
    fn default() -> Self {
        Self {
            families: BTreeMap::new(),
            observed_protocols: BTreeSet::new(),
            models: BTreeSet::new(),
            firmware_version: None,
            captured_hostname: None,
            captured_vendor_class: None,
            last_seen_ns: 0,
        }
    }
}

/// Bounded per-host signal cache with TTL expiration and coldest-entry eviction.
pub struct HostSignalCache {
    capacity: usize,
    ttl_ns: i64,
    entries: HashMap<(u32, AnchorKey), CachedHost>,
}

impl HostSignalCache {
    pub fn new(capacity: usize, ttl: Duration) -> Self {
        Self {
            capacity: capacity.max(1),
            ttl_ns: ttl.as_nanos().min(i64::MAX as u128) as i64,
            entries: HashMap::new(),
        }
    }

    pub fn record(
        &mut self,
        interface_index: u32,
        anchor: AnchorKey,
        family: EvidenceFamily,
        signals: HostSignals,
        observed_at_unix_nano: i64,
        capture_flags: CaptureFlags,
    ) {
        self.evict_expired(observed_at_unix_nano);
        let key = (interface_index, anchor);
        if !self.entries.contains_key(&key)
            && self.entries.len() >= self.capacity
            && let Some(coldest) = self
                .entries
                .iter()
                .min_by_key(|(_, host)| host.last_seen_ns)
                .map(|(k, _)| *k)
        {
            self.entries.remove(&coldest);
        }

        let host = self.entries.entry(key).or_default();
        host.last_seen_ns = host.last_seen_ns.max(observed_at_unix_nano);
        if let Some(proto) = &signals.protocol
            && host.observed_protocols.len() < MAX_OBSERVED_PROTOCOLS
        {
            host.observed_protocols.insert(proto.to_ascii_lowercase());
        }
        for model in [
            signals.mdns_model.as_deref(),
            signals.onvif_hardware.as_deref(),
            signals.ipp_model_hint.as_deref(),
        ]
        .into_iter()
        .flatten()
        {
            let trimmed = model.trim();
            if !trimmed.is_empty() && host.models.len() < 8 {
                host.models.insert(trimmed.to_owned());
            }
        }
        if host.firmware_version.is_none()
            && let Some(fw) = signals.firmware_version.as_deref()
            && !fw.trim().is_empty()
        {
            host.firmware_version = Some(fw.trim().to_owned());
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

        // One slot per orthogonal family: repeated traffic replaces the family
        // slot rather than duplicating entries or inflating confidence.
        host.families.insert(
            family,
            FamilyState {
                signals,
                observed_at_unix_nano,
            },
        );
    }

    pub fn evict_expired(&mut self, now_unix_nano: i64) {
        let ttl = self.ttl_ns;
        self.entries
            .retain(|_, host| now_unix_nano.saturating_sub(host.last_seen_ns) <= ttl);
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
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
        self.cache.record(
            interface_index,
            anchor,
            family,
            signals,
            observed_at_unix_nano,
            self.capture_flags,
        );
        self.classify(interface_index, anchor)
    }

    pub fn classify(
        &self,
        interface_index: u32,
        anchor: AnchorKey,
    ) -> Option<AssetClassificationObservation> {
        let host = self.cache.entries.get(&(interface_index, anchor))?;
        let mut family_matches: Vec<(&ClassificationRule, i64)> = Vec::new();

        for (family, state) in &host.families {
            if let Some(rule) = self.pack.rules.iter().find(|rule| {
                rule.enabled && rule.family == *family && rule_matches(rule, &state.signals)
            }) {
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

        let (winner, winner_ts) = family_matches[0];
        let asset_class = winner
            .set
            .asset_class
            .clone()
            .unwrap_or_else(|| "unknown".to_owned());
        let vendor_name = family_matches
            .iter()
            .find_map(|(rule, _)| rule.set.vendor_name.clone());
        let os_family = family_matches
            .iter()
            .find_map(|(rule, _)| rule.set.os_family.clone());
        let role = winner.set.role.clone().or_else(|| {
            family_matches
                .iter()
                .find_map(|(rule, _)| rule.set.role.clone())
        });
        let purdue_level = family_matches
            .iter()
            .find_map(|(rule, _)| rule.set.purdue_level);

        // Model ambiguity rule: omit `model` when multiple conflicting models
        // were observed on the same anchor rather than picking the first sorted.
        let model = match host.models.len() {
            1 => host.models.iter().next().cloned(),
            0 => winner.set.model.clone(),
            _ => None,
        };

        let disagreement = has_disagreement(&family_matches, &asset_class, vendor_name.as_deref());
        let mut confidence = winner.confidence;
        if family_matches
            .iter()
            .skip(1)
            .any(|(rule, _)| rule.set.asset_class.as_deref() == Some(asset_class.as_str()))
        {
            confidence = confidence.saturating_add(5).min(95);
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
            firmware_version: host
                .firmware_version
                .clone()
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
            observed_at_unix_nano: winner_ts,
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
pub struct ClassificationCoalescer {
    refresh_interval_ns: i64,
    last_sent: HashMap<(u32, AnchorKey), ([u8; 32], i64)>,
}

impl ClassificationCoalescer {
    pub fn new(refresh_interval: Duration) -> Self {
        Self {
            refresh_interval_ns: refresh_interval.as_nanos().min(i64::MAX as u128) as i64,
            last_sent: HashMap::new(),
        }
    }

    pub fn should_emit(
        &mut self,
        anchor: AnchorKey,
        observation: &AssetClassificationObservation,
    ) -> bool {
        let key = (observation.interface_index, anchor);
        let digest = observation.digest();
        let now = observation.observed_at_unix_nano;
        if let Some((prev_digest, prev_ts)) = self.last_sent.get(&key)
            && *prev_digest == digest
            && now.saturating_sub(*prev_ts) < self.refresh_interval_ns
        {
            return false;
        }
        self.last_sent.insert(key, (digest, now));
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
    contains_any_substr(
        signals.dhcp_vendor_class.as_deref(),
        &m.dhcp_vendor_class_contains,
    ) || exact_any(signals.dhcp_prl_csv.as_deref(), &m.dhcp_prl_exact)
        || contains_any_substr(signals.ssdp_target_type.as_deref(), &m.ssdp_target_contains)
        || contains_any_substr(signals.ssdp_server.as_deref(), &m.ssdp_server_contains)
        || list_contains_any(&signals.nbns_roles, &m.nbns_roles_contains)
        || list_contains_any(&signals.onvif_types, &m.onvif_types_contains)
        || contains_any_substr(signals.rtsp_server.as_deref(), &m.rtsp_server_contains)
        || contains_any_substr(signals.sip_banner.as_deref(), &m.sip_banner_contains)
        || list_contains_any(&signals.mdns_services, &m.mdns_services_contains)
        || contains_any_substr(signals.p0f_os_family.as_deref(), &m.p0f_os_family_contains)
        || exact_any(signals.ja4.as_deref(), &m.ja4_exact)
        || exact_any(signals.hassh.as_deref(), &m.hassh_exact)
        || contains_any_substr(signals.recog_product.as_deref(), &m.recog_product_contains)
        || contains_any_substr(signals.protocol.as_deref(), &m.protocols_contains)
}

fn contains_any_substr(value: Option<&str>, patterns: &[String]) -> bool {
    let Some(value) = value else {
        return false;
    };
    let lower = value.to_ascii_lowercase();
    patterns
        .iter()
        .any(|pat| !pat.is_empty() && lower.contains(&pat.to_ascii_lowercase()))
}

fn exact_any(value: Option<&str>, patterns: &[String]) -> bool {
    let Some(value) = value else {
        return false;
    };
    patterns.iter().any(|pat| value.eq_ignore_ascii_case(pat))
}

fn list_contains_any(values: &[String], patterns: &[String]) -> bool {
    values.iter().any(|value| {
        let lower = value.to_ascii_lowercase();
        patterns
            .iter()
            .any(|pat| !pat.is_empty() && lower.contains(&pat.to_ascii_lowercase()))
    })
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
        assert_eq!(round_trip.schema, ASSET_CLASSIFICATION_SCHEMA);
        assert_eq!(round_trip.rule_pack_sha256.len(), 64);
    }

    #[test]
    fn repeated_packets_in_one_family_do_not_inflate_confidence() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Ip("192.0.2.20".parse().unwrap());
        let first = engine
            .observe(
                1,
                anchor,
                EvidenceFamily::TcpP0f,
                HostSignals {
                    protocol: Some("tcp".to_owned()),
                    p0f_os_family: Some("Linux".to_owned()),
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
                    EvidenceFamily::TcpP0f,
                    HostSignals {
                        protocol: Some("tcp".to_owned()),
                        p0f_os_family: Some("Linux".to_owned()),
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
    fn disagreement_caps_confidence_and_conflicting_models_omit_model() {
        let mut engine = test_engine(CaptureFlags::default());
        let anchor = AnchorKey::Mac([0x00, 0x00, 0x5e, 0x00, 0x53, 0x22]);

        engine.observe(
            1,
            anchor,
            EvidenceFamily::IppJetdirect,
            HostSignals {
                protocol: Some("ipp".to_owned()),
                ipp_model_hint: Some("Model-A".to_owned()),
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
                    onvif_hardware: Some("Model-B".to_owned()),
                    ..Default::default()
                },
                2_000,
            )
            .unwrap();

        assert!(obs.disagreement);
        assert!(obs.confidence <= DISAGREEMENT_CONFIDENCE_CAP);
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
                EvidenceFamily::TcpP0f,
                HostSignals {
                    p0f_os_family: Some("Linux".to_owned()),
                    ..Default::default()
                },
                i64::from(idx) * 1_000,
            );
        }
        assert_eq!(engine.cache_len(), 4);
    }

    #[test]
    fn capture_flags_and_coalescer_and_pack_validation() {
        let mut engine = test_engine(CaptureFlags {
            dhcp_hostname: true,
            dhcp_vendor_class: true,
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

        let mut coalescer = ClassificationCoalescer::new(Duration::from_secs(60));
        assert!(coalescer.should_emit(anchor, &obs));
        assert!(!coalescer.should_emit(anchor, &obs));
        let mut later = obs.clone();
        later.observed_at_unix_nano += 61_000_000_000;
        assert!(coalescer.should_emit(anchor, &later));

        let bad_pack = r#"{"schema_version":99,"pack_version":"1","rules":[]}"#;
        assert!(RulePack::from_json(bad_pack).is_err());
    }
}

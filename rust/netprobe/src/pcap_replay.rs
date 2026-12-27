//! Pure-Rust, zero-`libpcap` PCAP / PCAPNG replay engine for offline validation
//! of `serviceradar-netprobe`'s passive DPI, fingerprint, and asset
//! classification pipelines.

mod reader;

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::File,
    io::{BufReader, Cursor, Read},
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    path::Path,
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::{
    af_xdp_classifier::{AF_INET, AF_INET6, FlowKey},
    classifier::{
        AnchorKey, AssetClassificationObservation, CaptureFlags, ClassifierEngine,
        DEFAULT_CACHE_CAPACITY, EvidenceFamily, HostSignals, RulePack,
    },
    dpi::DpiPipeline,
    fingerprint::{EndpointFingerprintSnapshot, FLOW_ENDPOINT_A, FingerprintAccumulator},
    runtime_config::OtProtocolFlags,
};

use self::reader::{PacketSink, decode_link_frame, read_capture_stream};

#[allow(unused_imports)]
pub use self::reader::{
    LINKTYPE_ETHERNET, LINKTYPE_LINUX_SLL, LINKTYPE_LINUX_SLL2, LINKTYPE_NULL, LINKTYPE_RAW,
};

pub const DEFAULT_REPLAY_INTERFACE: &str = "replay0";
pub const DEFAULT_REPLAY_IFINDEX: u32 = 1;

const REPLAY_CACHE_TTL: Duration = Duration::from_secs(365 * 86_400);

#[derive(Clone, Debug)]
pub struct ReplayOptions {
    pub interface_name: String,
    pub ifindex: u32,
    pub ot_flags: OtProtocolFlags,
    pub capture_flags: CaptureFlags,
    pub rule_pack: Arc<RulePack>,
}

impl ReplayOptions {
    pub fn with_rule_pack(rule_pack: Arc<RulePack>) -> Self {
        Self {
            interface_name: DEFAULT_REPLAY_INTERFACE.to_owned(),
            ifindex: DEFAULT_REPLAY_IFINDEX,
            ot_flags: all_ot_protocol_flags(),
            capture_flags: CaptureFlags::default(),
            rule_pack,
        }
    }

    pub fn bundled() -> Result<Self> {
        Ok(Self::with_rule_pack(Arc::new(RulePack::bundled()?)))
    }
}

pub const fn all_ot_protocol_flags() -> OtProtocolFlags {
    OtProtocolFlags {
        modbus_tcp: true,
        ethernet_ip_cip: true,
        bacnet_ip: true,
        s7comm: true,
        opc_ua: true,
        dnp3: true,
        iec104: true,
        profinet_dcp: true,
        cea852_lonworks: true,
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
pub struct HostFingerprints {
    pub ja4: Vec<String>,
    pub hassh: Vec<String>,
    pub recog_products: Vec<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct HostReplaySummary {
    pub host_key: String,
    pub ip: Option<String>,
    pub mac: Option<String>,
    pub discovered_protocols: Vec<String>,
    pub ot_protocols: Vec<String>,
    pub fingerprints: HostFingerprints,
    pub evidence_families: Vec<String>,
    pub matched_rule_ids: Vec<String>,
    pub confidence: Option<u8>,
    pub disagreement: bool,
    pub device_class: Option<String>,
    pub device_role: Option<String>,
    pub vendor_name: Option<String>,
    pub model: Option<String>,
    pub os_family: Option<String>,
    pub firmware_version: Option<String>,
    pub purdue_level: Option<u8>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ReplayReport {
    pub format: String,
    pub rule_pack_version: String,
    pub rule_pack_sha256: String,
    pub packets_read: u64,
    pub packets_parsed: u64,
    pub packets_skipped: u64,
    pub duration_ms: u64,
    pub hosts: Vec<HostReplaySummary>,
}

#[derive(Default)]
struct HostAccumulator {
    anchor: Option<AnchorKey>,
    ip: Option<String>,
    mac: Option<String>,
    discovered_protocols: BTreeSet<String>,
    ot_protocols: BTreeSet<String>,
    ja4: BTreeSet<String>,
    hassh: BTreeSet<String>,
    recog_products: BTreeSet<String>,
    evidence_families: BTreeSet<String>,
    observation: Option<AssetClassificationObservation>,
}

struct ReplaySession {
    options: ReplayOptions,
    dpi: DpiPipeline,
    fp_accumulator: FingerprintAccumulator,
    classifier: ClassifierEngine,
    hosts: BTreeMap<String, HostAccumulator>,
    packets_read: u64,
    packets_parsed: u64,
    packets_skipped: u64,
    min_ts_ns: Option<i64>,
    max_ts_ns: Option<i64>,
}

impl PacketSink for ReplaySession {
    fn on_packet_read(&mut self) {
        self.packets_read = self.packets_read.saturating_add(1);
    }

    fn on_packet_skipped(&mut self) {
        self.packets_skipped = self.packets_skipped.saturating_add(1);
    }

    fn on_packet(&mut self, link_type: u32, interface_name: &str, ts_ns: i64, raw: &[u8]) {
        self.process_packet(link_type, interface_name, ts_ns, raw);
    }
}

impl ReplaySession {
    fn new(options: ReplayOptions) -> Self {
        let classifier = ClassifierEngine::new(
            Arc::clone(&options.rule_pack),
            DEFAULT_CACHE_CAPACITY.max(65_536),
            REPLAY_CACHE_TTL,
            options.capture_flags,
        );
        Self {
            options,
            dpi: DpiPipeline::phase2(),
            fp_accumulator: FingerprintAccumulator::default(),
            classifier,
            hosts: BTreeMap::new(),
            packets_read: 0,
            packets_parsed: 0,
            packets_skipped: 0,
            min_ts_ns: None,
            max_ts_ns: None,
        }
    }

    fn host_for_anchor(&mut self, anchor: AnchorKey) -> &mut HostAccumulator {
        let key = anchor_display_key(anchor);
        let entry = self.hosts.entry(key).or_default();
        if entry.anchor.is_none() {
            entry.anchor = Some(anchor);
            entry.ip = anchor.ip_string();
            entry.mac = anchor.mac_string();
        }
        entry
    }

    fn observe_signal(
        &mut self,
        anchor: AnchorKey,
        family: EvidenceFamily,
        signals: HostSignals,
        is_ot: bool,
        ts_ns: i64,
    ) {
        let proto = signals.protocol.clone();
        let obs = self
            .classifier
            .observe(self.options.ifindex, anchor, family, signals, ts_ns);
        let host = self.host_for_anchor(anchor);
        host.evidence_families.insert(family.as_str().to_owned());
        if let Some(proto) = proto {
            let lower = proto.to_ascii_lowercase();
            if is_ot {
                host.ot_protocols.insert(lower.clone());
            }
            host.discovered_protocols.insert(lower);
        }
        if let Some(obs) = obs {
            host.observation = Some(obs);
        }
    }

    fn record_timestamp(&mut self, ts_ns: i64) {
        if ts_ns <= 0 {
            return;
        }
        self.min_ts_ns = Some(self.min_ts_ns.map_or(ts_ns, |cur| cur.min(ts_ns)));
        self.max_ts_ns = Some(self.max_ts_ns.map_or(ts_ns, |cur| cur.max(ts_ns)));
    }

    fn process_packet(&mut self, link_type: u32, interface_name: &str, ts_ns: i64, raw: &[u8]) {
        let Some(decoded) = decode_link_frame(link_type, raw) else {
            self.packets_skipped = self.packets_skipped.saturating_add(1);
            return;
        };
        self.packets_parsed = self.packets_parsed.saturating_add(1);
        self.record_timestamp(ts_ns);

        // 1. Standard production L7 DPI + JA4 / HASSH / Recog fingerprint extraction.
        let dpi_events = self.dpi.analyze_packet_with_fingerprints(
            interface_name,
            self.options.ifindex,
            ts_ns,
            decoded.link_type,
            decoded.packet,
            Some(&self.fp_accumulator),
        );
        for event in dpi_events {
            if let Ok(src_ip) = event.source_ip.parse::<IpAddr>() {
                let anchor = AnchorKey::Ip(src_ip);
                self.host_for_anchor(anchor)
                    .discovered_protocols
                    .insert(event.protocol.to_ascii_lowercase());
            }
        }
        for snap in self.fp_accumulator.drain_all() {
            self.apply_fingerprint_snapshot(snap, ts_ns);
        }

        // 2. Phase 1 passive IT classification signals (DHCP, SSDP, NBNS, LLMNR, ONVIF/RTSP, SIP, IPP).
        if let Some((anchor, family, signals)) =
            DpiPipeline::observe_classification_packet(decoded.packet, self.options.capture_flags)
        {
            self.observe_signal(anchor, family, signals, false, ts_ns);
        }

        // 3. Phase 2 IP-carried OT / ICS / BMS dissectors.
        if let Some((anchor, family, signals)) = DpiPipeline::observe_ot_classification_packet(
            decoded.packet,
            self.options.ot_flags,
            self.options.capture_flags,
        ) {
            self.observe_signal(anchor, family, signals, true, ts_ns);
        }

        // 4. Phase 2 L2 PROFINET DCP (0x8892).
        if let Some(eth_frame) = decoded.eth_frame.as_deref() {
            let allowed = [interface_name.to_owned()];
            if let Some((anchor, family, signals)) = DpiPipeline::observe_profinet_dcp_frame(
                eth_frame,
                interface_name,
                &allowed,
                self.options.ot_flags,
                self.options.capture_flags,
            ) {
                self.observe_signal(anchor, family, signals, true, ts_ns);
            }
        }
    }

    fn apply_fingerprint_snapshot(&mut self, snap: EndpointFingerprintSnapshot, ts_ns: i64) {
        let Some(src_ip) = endpoint_ip(&snap.key.1, snap.key.2) else {
            return;
        };
        let anchor = AnchorKey::Ip(src_ip);
        if let Some(ja4) = snap.ja4 {
            self.host_for_anchor(anchor).ja4.insert(ja4.clone());
            self.observe_signal(
                anchor,
                EvidenceFamily::TlsJa4,
                HostSignals {
                    protocol: Some("tls".to_owned()),
                    ja4: Some(ja4),
                    ..Default::default()
                },
                false,
                ts_ns,
            );
        }
        if let Some(hassh) = snap.hassh_client.or(snap.hassh_server) {
            self.host_for_anchor(anchor).hassh.insert(hassh.clone());
            self.observe_signal(
                anchor,
                EvidenceFamily::SshHassh,
                HostSignals {
                    protocol: Some("ssh".to_owned()),
                    hassh: Some(hassh),
                    ..Default::default()
                },
                false,
                ts_ns,
            );
        }
        for recog in snap.recog_matches {
            if let Some(product) = recog.label.product.clone() {
                self.host_for_anchor(anchor)
                    .recog_products
                    .insert(product.clone());
                self.observe_signal(
                    anchor,
                    EvidenceFamily::L7Banner,
                    HostSignals {
                        recog_product: Some(product),
                        recog_version: recog.label.version,
                        recog_os_family: recog.label.os_family,
                        ..Default::default()
                    },
                    false,
                    ts_ns,
                );
            }
        }
    }

    fn finish(self, format: &str) -> ReplayReport {
        let duration_ms = match (self.min_ts_ns, self.max_ts_ns) {
            (Some(min), Some(max)) if max >= min => {
                ((i128::from(max) - i128::from(min)) / 1_000_000) as u64
            }
            _ => 0,
        };
        let hosts = self
            .hosts
            .into_iter()
            .map(|(host_key, host)| {
                let mut evidence_families = host.evidence_families;
                let mut discovered_protocols = host.discovered_protocols;
                let (
                    matched_rule_ids,
                    confidence,
                    disagreement,
                    device_class,
                    device_role,
                    vendor_name,
                    model,
                    os_family,
                    firmware_version,
                    purdue_level,
                ) = match host.observation {
                    Some(obs) => {
                        for src in &obs.evidence_sources {
                            evidence_families.insert(src.family.clone());
                        }
                        for proto in &obs.observed_protocols {
                            discovered_protocols.insert(proto.clone());
                        }
                        (
                            obs.matched_rule_ids,
                            Some(obs.confidence),
                            obs.disagreement,
                            Some(obs.asset_class),
                            obs.role,
                            obs.vendor_name,
                            obs.model,
                            obs.os_family,
                            obs.firmware_version,
                            obs.purdue_level,
                        )
                    }
                    None => (
                        Vec::new(),
                        None,
                        false,
                        None,
                        None,
                        None,
                        None,
                        None,
                        None,
                        None,
                    ),
                };
                HostReplaySummary {
                    host_key,
                    ip: host.ip,
                    mac: host.mac,
                    discovered_protocols: discovered_protocols.into_iter().collect(),
                    ot_protocols: host.ot_protocols.into_iter().collect(),
                    fingerprints: HostFingerprints {
                        ja4: host.ja4.into_iter().collect(),
                        hassh: host.hassh.into_iter().collect(),
                        recog_products: host.recog_products.into_iter().collect(),
                    },
                    evidence_families: evidence_families.into_iter().collect(),
                    matched_rule_ids,
                    confidence,
                    disagreement,
                    device_class,
                    device_role,
                    vendor_name,
                    model,
                    os_family,
                    firmware_version,
                    purdue_level,
                }
            })
            .collect();

        ReplayReport {
            format: format.to_owned(),
            rule_pack_version: self.options.rule_pack.version.clone(),
            rule_pack_sha256: self.options.rule_pack.sha256.clone(),
            packets_read: self.packets_read,
            packets_parsed: self.packets_parsed,
            packets_skipped: self.packets_skipped,
            duration_ms,
            hosts,
        }
    }
}

pub fn replay_file(path: &Path, options: ReplayOptions) -> Result<ReplayReport> {
    let file = File::open(path).with_context(|| format!("failed to open {}", path.display()))?;
    let mut reader = BufReader::new(file);
    replay_reader(&mut reader, options)
}

pub fn replay_bytes(bytes: &[u8], options: ReplayOptions) -> Result<ReplayReport> {
    let mut cursor = Cursor::new(bytes);
    replay_reader(&mut cursor, options)
}

pub fn replay_reader(reader: &mut dyn Read, options: ReplayOptions) -> Result<ReplayReport> {
    let default_iface = options.interface_name.clone();
    let mut session = ReplaySession::new(options);
    let format = read_capture_stream(reader, &default_iface, &mut session)?;
    Ok(session.finish(format))
}

fn endpoint_ip(flow_key: &FlowKey, source_endpoint: u8) -> Option<IpAddr> {
    let bytes = if source_endpoint == FLOW_ENDPOINT_A {
        &flow_key.endpoint_a_addr
    } else {
        &flow_key.endpoint_b_addr
    };
    match flow_key.address_family {
        AF_INET => Some(IpAddr::V4(Ipv4Addr::new(
            bytes[0], bytes[1], bytes[2], bytes[3],
        ))),
        AF_INET6 => Some(IpAddr::V6(Ipv6Addr::from(*bytes))),
        _ => None,
    }
}

fn anchor_display_key(anchor: AnchorKey) -> String {
    match anchor {
        AnchorKey::Ip(ip) => ip.to_string(),
        AnchorKey::Mac(octets) => crate::census::MacAddress::new(octets).to_string(),
    }
}

pub fn format_table(report: &ReplayReport) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "format={} rules={} packets_read={} parsed={} skipped={} duration_ms={} hosts={}\n",
        report.format,
        report.rule_pack_version,
        report.packets_read,
        report.packets_parsed,
        report.packets_skipped,
        report.duration_ms,
        report.hosts.len()
    ));
    out.push_str(&format!(
        "{:<20} {:<16} {:<20} {:<18} {:<5} {:<8} {:<24} {}\n",
        "HOST", "CLASS", "ROLE", "VENDOR", "CONF", "DISAGREE", "PROTOCOLS", "RULES"
    ));
    for host in &report.hosts {
        let conf = host
            .confidence
            .map_or_else(|| "-".to_owned(), |c| c.to_string());
        out.push_str(&format!(
            "{:<20} {:<16} {:<20} {:<18} {:<5} {:<8} {:<24} {}\n",
            host.host_key,
            host.device_class.as_deref().unwrap_or("-"),
            host.device_role.as_deref().unwrap_or("-"),
            host.vendor_name.as_deref().unwrap_or("-"),
            conf,
            host.disagreement,
            host.discovered_protocols.join(","),
            host.matched_rule_ids.join(","),
        ));
    }
    out
}

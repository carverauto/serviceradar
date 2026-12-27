use std::{
    collections::{HashMap, HashSet},
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    sync::{Arc, Mutex},
};
// Only the Linux ring-reader publishes fingerprints.
#[cfg(target_os = "linux")]
use tokio::sync::broadcast;

#[cfg(target_os = "linux")]
use std::{
    sync::atomic::{AtomicBool, Ordering},
    thread::{self, JoinHandle},
    time::Duration,
};

use crate::hassh;
use crate::proto::netprobe::{
    FingerprintDisagreement, FingerprintEvent, FingerprintMatch, LicenseCleanFingerprint,
    OsMatch as ProtoOsMatch, P0fFingerprintMatch, RecogFingerprintMatch, fingerprint_event,
};
use crate::recog::{self, RecogLabel, RecogService};
use crate::runtime_config::{EvidencePolicy, FingerprintPolicy};
use crate::{
    af_xdp_classifier::FlowKey,
    os_matcher::{self, FingerprintSignal, OsMatchInput, P0fObservation, SignalDisagreement},
    p0f_matcher::{P0fMatch, P0fMatcher},
};
#[cfg(target_os = "linux")]
use crate::{metrics::Metrics, runtime_config::FingerprintEventGate};
#[cfg(target_os = "linux")]
use anyhow::Result;

#[cfg(target_os = "linux")]
const P0F_RING_IDLE_SLEEP: Duration = Duration::from_millis(1);
const FINGERPRINT_ACCUMULATOR_TTL_NS: u64 = 30_000_000_000;
const FINGERPRINT_ACCUMULATOR_SWEEP_INTERVAL_NS: u64 = 1_000_000_000;
const FINGERPRINT_ACCUMULATOR_MAX_ENTRIES: usize = 65_536;

pub const FINGERPRINT_ENGINE_VERSION: &str = "serviceradar-license-clean/1";
pub const P0F_CORPUS_REVISION: &str =
    "p0f-3.09b:p0f.fp:sha256:45f27bcc65de0f64bc69356dc0662e3366e05e67a0e98fd2251808e253b6be40";
pub const SERVICERADAR_ADDITIONS_REVISION: &str = "serviceradar-additions.fp:sha256:2ab43ef6a172ec7329f77a5b8d01779c7c9b33e1f8e887981dbdb59e3debf68e";
pub const JA4_BASE_SPEC_REVISION: &str = "foxio-ja4-base:LICENSE-JA4:sha256:094300333d31ef3da914a2e8894dc933a39fc1c538bf1b58f9b37d08701ab29f";
pub const MUONFP_CORPUS_REVISION: &str = "muonfp:fa507cc944ebbf63d6748cbdeda9f4c4b0680791:spec-sha256:955be749c4010bdc8bf52a3b4e3e95d062225c6d20fa222de2fe5b509f47363c";
pub const RECOG_CORPUS_REVISION: &str = "recog:v3.1.25:2d99f217e70aeca8f1c9a1fb298f88a2211292a3:xml-sha256:0e334bf22024b0490e75c9e0f4c7019ce2adee1789cd00cb986387c3d842ef29";
pub const SATORI_CORPUS_REVISION: &str = "satori:73fa88fe6549995c68760be10631382df4ec1d1c:xml-sha256:71f053ec3623b7aed65a18ee81980ff42872032b97141a808cf74044fc45b30b";
pub const SERVICERADAR_RECOG_ADDITIONS_REVISION: &str = "serviceradar-recog-additions:none";
#[allow(dead_code)]
const EVENT_VERSION: u16 = 1;
#[allow(dead_code)]
const AF_INET: u16 = 2;
#[allow(dead_code)]
const AF_INET6: u16 = 10;
pub(crate) const FLOW_ENDPOINT_A: u8 = 1;
pub(crate) const FLOW_ENDPOINT_B: u8 = 2;
// Wire size of the eBPF TcpSynSignatureRecord (#[repr(C)], see
// rust/netprobe/ebpf/src/lib.rs). Userspace decodes it then builds the p0f
// signature string itself via crate::p0f_encode.
#[allow(dead_code)]
const TCP_SYN_RING_RECORD_LEN: usize = 112;

#[cfg(target_os = "linux")]
const P0F_RING_MAX_RECORDS_PER_POLL: usize = 64;

/// The capture interface index, a canonical flow, and the endpoint
/// (`FLOW_ENDPOINT_A` / `FLOW_ENDPOINT_B`) that sent the observed packet, so
/// neither client and server evidence nor overlapping address spaces seen on
/// different interfaces ever merge.
pub type EndpointKey = (u32, FlowKey, u8);

#[derive(Clone, Debug, Default)]
pub struct FingerprintAccumulator {
    inner: Arc<Mutex<AccumulatorState>>,
}

#[derive(Debug, Default)]
struct AccumulatorState {
    flows: HashMap<EndpointKey, AccumulatedFingerprint>,
    pending_enrichment: HashSet<EndpointKey>,
    last_sweep_ns: u64,
    discarded_pending: u64,
    rejected_at_capacity: u64,
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
struct AccumulatorDrops {
    expired: u64,
    capacity: u64,
}

impl AccumulatorState {
    fn sweep_if_due(&mut self, now_ns: u64) {
        if now_ns.abs_diff(self.last_sweep_ns) < FINGERPRINT_ACCUMULATOR_SWEEP_INTERVAL_NS {
            return;
        }
        self.last_sweep_ns = now_ns;
        let pending = &mut self.pending_enrichment;
        let discarded = &mut self.discarded_pending;
        self.flows.retain(|key, entry| {
            let keep = entry.is_fresh(now_ns);
            if !keep && pending.remove(key) {
                *discarded += 1;
            }
            keep
        });
    }

    fn fresh(&mut self, key: &EndpointKey, now_ns: u64) -> Option<&AccumulatedFingerprint> {
        self.sweep_if_due(now_ns);
        self.flows.get(key).filter(|entry| entry.is_fresh(now_ns))
    }

    fn entry_mut(&mut self, key: EndpointKey, now_ns: u64) -> Option<&mut AccumulatedFingerprint> {
        self.sweep_if_due(now_ns);
        if !self.flows.contains_key(&key) && self.flows.len() >= FINGERPRINT_ACCUMULATOR_MAX_ENTRIES
        {
            self.rejected_at_capacity += 1;
            return None;
        }
        let entry = self.flows.entry(key).or_default();
        if !entry.is_fresh(now_ns) {
            *entry = AccumulatedFingerprint::default();
            if self.pending_enrichment.remove(&key) {
                self.discarded_pending += 1;
            }
        }
        entry.last_observed_ns = entry.last_observed_ns.max(now_ns);
        Some(entry)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DpiPayloadContext {
    pub ifindex: u32,
    pub flow_key: FlowKey,
    pub source_endpoint: u8,
    pub source_port: u16,
    pub destination_port: u16,
    pub transport_protocol: &'static str,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RecogObservation {
    pub service: RecogService,
    pub label: RecogLabel,
    pub observed_ns: u64,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct EndpointFingerprintSnapshot {
    pub key: EndpointKey,
    pub ja4: Option<String>,
    pub hassh_client: Option<String>,
    pub hassh_server: Option<String>,
    pub recog_matches: Vec<RecogObservation>,
}

#[derive(Clone, Debug, Default)]
struct AccumulatedFingerprint {
    ja4: Option<String>,
    hassh: Option<hassh::HasshPair>,
    recog_matches: Vec<RecogObservation>,
    last_observed_ns: u64,
    ja4_observed_ns: u64,
    hassh_observed_ns: u64,
    connection_isn: Option<u32>,
    version: u64,
    published_version: u64,
    published_syn: Option<PublishedSyn>,
}

impl AccumulatedFingerprint {
    fn is_fresh(&self, now_ns: u64) -> bool {
        now_ns.saturating_sub(self.last_observed_ns) <= FINGERPRINT_ACCUMULATOR_TTL_NS
    }

    fn restricted(mut self, policy: EvidencePolicy) -> Self {
        if !policy.tls {
            self.ja4 = None;
        }
        if !policy.http {
            self.recog_matches
                .retain(|matched| matched.service != RecogService::HttpServer);
        }
        self
    }
}

#[derive(Clone, Debug)]
struct PublishedSyn {
    isn: u32,
    source_ip: IpAddr,
    interface_name: String,
    p0f_signature: String,
    matched: P0fMatch,
    evidence: Option<fingerprint_event::Evidence>,
}

impl PublishedSyn {
    fn event(
        &self,
        observed_at_unix_nano: i64,
        accumulated: Option<AccumulatedFingerprint>,
    ) -> FingerprintEvent {
        license_clean_p0f_event_with_accumulated(
            self.source_ip,
            &self.interface_name,
            observed_at_unix_nano,
            self.p0f_signature.clone(),
            self.matched.clone(),
            accumulated,
        )
    }
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
#[derive(Debug)]
struct FingerprintPublication {
    key: EndpointKey,
    syn: PublishedSyn,
    version: u64,
    policy: FingerprintPolicy,
    event: FingerprintEvent,
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
impl FingerprintAccumulator {
    pub fn observe_dpi_payload(
        &self,
        ifindex: u32,
        flow_key: FlowKey,
        source_endpoint: u8,
        payload: &[u8],
        observed_at_unix_nano: i64,
    ) {
        self.observe_dpi_payload_with_context(
            DpiPayloadContext {
                ifindex,
                flow_key,
                source_endpoint,
                source_port: 0,
                destination_port: 0,
                transport_protocol: "",
            },
            payload,
            observed_at_unix_nano,
        );
    }

    pub fn observe_dpi_payload_with_context(
        &self,
        context: DpiPayloadContext,
        payload: &[u8],
        observed_at_unix_nano: i64,
    ) {
        let observed_ns = observed_at_unix_nano.max(0) as u64;
        let ja4 = crate::ja4::fingerprint_tls_client_hello(payload);
        let hassh = hassh::fingerprint_ssh_kexinit(payload);
        let recog_matches = recog_observations(payload, context, observed_ns);
        if ja4.is_none() && hassh.is_none() && recog_matches.is_empty() {
            return;
        }

        let key = (context.ifindex, context.flow_key, context.source_endpoint);
        let mut guard = self
            .inner
            .lock()
            .expect("fingerprint accumulator lock poisoned");
        let inner = &mut *guard;
        let Some(entry) = inner.entry_mut(key, observed_ns) else {
            return;
        };
        let mut changed = false;
        if let Some(ja4) = ja4 {
            entry.ja4_observed_ns = entry.ja4_observed_ns.max(observed_ns);
            if entry.ja4.as_ref() != Some(&ja4) {
                entry.ja4 = Some(ja4);
                changed = true;
            }
        }
        if let Some(hassh) = hassh {
            entry.hassh_observed_ns = entry.hassh_observed_ns.max(observed_ns);
            if entry.hassh.as_ref() != Some(&hassh) {
                entry.hassh = Some(hassh);
                changed = true;
            }
        }
        changed |= upsert_recog_matches(entry, recog_matches);
        if changed {
            entry.version = entry.version.wrapping_add(1);
        }
        if entry.published_syn.is_some() && entry.version != entry.published_version {
            inner.pending_enrichment.insert(key);
        }
    }

    fn snapshot(
        &self,
        key: &EndpointKey,
        observed_ns: u64,
    ) -> (Option<AccumulatedFingerprint>, u64) {
        let mut inner = self
            .inner
            .lock()
            .expect("fingerprint accumulator lock poisoned");
        let snapshot = inner.fresh(key, observed_ns).cloned();
        let version = snapshot.as_ref().map_or(0, |entry| entry.version);
        (snapshot, version)
    }

    fn mark_published(&self, key: EndpointKey, syn: PublishedSyn, version: u64, observed_ns: u64) {
        let mut guard = self
            .inner
            .lock()
            .expect("fingerprint accumulator lock poisoned");
        let inner = &mut *guard;
        let Some(entry) = inner.entry_mut(key, observed_ns) else {
            return;
        };
        entry.connection_isn = Some(syn.isn);
        entry.published_syn = Some(syn);
        entry.published_version = version;
        if entry.version != version {
            inner.pending_enrichment.insert(key);
        }
    }

    pub fn drain_all(&self) -> Vec<EndpointFingerprintSnapshot> {
        let mut guard = self
            .inner
            .lock()
            .expect("fingerprint accumulator lock poisoned");
        if guard.flows.is_empty() {
            return Vec::new();
        }
        guard.pending_enrichment.clear();
        guard
            .flows
            .drain()
            .map(|(key, entry)| EndpointFingerprintSnapshot {
                key,
                ja4: entry.ja4,
                hassh_client: entry.hassh.as_ref().map(|pair| pair.client.md5.clone()),
                hassh_server: entry.hassh.as_ref().map(|pair| pair.server.md5.clone()),
                recog_matches: entry.recog_matches,
            })
            .collect()
    }

    /// Starts a new connection on `key` when a SYN with a different initial
    /// sequence number arrives: each signal last observed before that SYN
    /// belongs to an earlier connection and is dropped, as is the earlier
    /// published SYN.
    /// A retransmitted SYN (same sequence number) changes nothing, and
    /// evidence observed after the SYN is kept for payload processed first.
    fn begin_connection(&self, key: EndpointKey, isn: u32, syn_observed_ns: u64) {
        let mut guard = self
            .inner
            .lock()
            .expect("fingerprint accumulator lock poisoned");
        let inner = &mut *guard;
        let Some(entry) = inner.flows.get_mut(&key) else {
            return;
        };
        if entry.connection_isn == Some(isn) {
            return;
        }
        entry.connection_isn = Some(isn);
        if entry.ja4_observed_ns < syn_observed_ns {
            entry.ja4 = None;
        }
        if entry.hassh_observed_ns < syn_observed_ns {
            entry.hassh = None;
        }
        entry
            .recog_matches
            .retain(|matched| matched.observed_ns >= syn_observed_ns);
        entry.published_syn = None;
        entry.version = entry.version.wrapping_add(1);
        entry.published_version = entry.version;
        inner.pending_enrichment.remove(&key);
    }

    /// Drains pending enrichments, and the evidence dropped since the last
    /// drain because it expired unpublished or the accumulator was full.
    fn pending_enrichments(
        &self,
        policy_for: impl Fn(IpAddr) -> FingerprintPolicy,
    ) -> (Vec<FingerprintPublication>, AccumulatorDrops) {
        let (pending, drops): (Vec<(EndpointKey, AccumulatedFingerprint)>, AccumulatorDrops) = {
            let mut guard = self
                .inner
                .lock()
                .expect("fingerprint accumulator lock poisoned");
            let inner = &mut *guard;
            let pending = inner
                .pending_enrichment
                .drain()
                .filter_map(|key| Some((key, inner.flows.get(&key)?.clone())))
                .collect();
            let drops = AccumulatorDrops {
                expired: std::mem::take(&mut inner.discarded_pending),
                capacity: std::mem::take(&mut inner.rejected_at_capacity),
            };
            (pending, drops)
        };
        let publications = pending
            .into_iter()
            .filter_map(|(key, entry)| {
                let syn = entry.published_syn.clone()?;
                let version = entry.version;
                let observed_at = entry.last_observed_ns.min(i64::MAX as u64) as i64;
                let policy = policy_for(syn.source_ip);
                let event = syn.event(observed_at, Some(entry.restricted(policy.evidence())));
                (event.evidence != syn.evidence).then_some(FingerprintPublication {
                    key,
                    syn,
                    version,
                    policy,
                    event,
                })
            })
            .collect();
        (publications, drops)
    }
}

fn upsert_recog_matches(
    entry: &mut AccumulatedFingerprint,
    recog_matches: Vec<RecogObservation>,
) -> bool {
    let mut changed = false;
    for matched in recog_matches {
        if let Some(existing) = entry
            .recog_matches
            .iter_mut()
            .find(|existing| existing.service == matched.service)
        {
            let observed_ns = existing.observed_ns.max(matched.observed_ns);
            if existing.label != matched.label {
                *existing = matched;
                changed = true;
            }
            existing.observed_ns = observed_ns;
        } else {
            entry.recog_matches.push(matched);
            changed = true;
        }
    }
    changed
}

fn recog_observations(
    payload: &[u8],
    context: DpiPayloadContext,
    observed_ns: u64,
) -> Vec<RecogObservation> {
    let mut observations = Vec::new();

    if let Some(server) = http_response_server_banner(payload) {
        push_recog_match(
            &mut observations,
            observed_ns,
            RecogService::HttpServer,
            server,
        );
    }
    if let Some(ssh) = ssh_banner(payload) {
        push_recog_match(&mut observations, observed_ns, RecogService::SshBanner, ssh);
    }
    if context.transport_protocol == "tcp"
        && has_port(context, 21)
        && let Some(ftp) = status_line_banner(payload)
    {
        push_recog_match(&mut observations, observed_ns, RecogService::FtpBanner, ftp);
    }
    if context.transport_protocol == "tcp"
        && [25, 465, 587].iter().any(|port| has_port(context, *port))
        && let Some(smtp) = status_line_banner(payload)
    {
        push_recog_match(
            &mut observations,
            observed_ns,
            RecogService::SmtpBanner,
            smtp,
        );
    }
    if context.transport_protocol == "tcp"
        && has_port(context, 23)
        && let Some(telnet) = first_text_line(payload)
    {
        push_recog_match(
            &mut observations,
            observed_ns,
            RecogService::TelnetBanner,
            telnet,
        );
    }
    if context.transport_protocol == "tcp"
        && [139, 445].iter().any(|port| has_port(context, *port))
        && let Some(smb) = first_text_line(payload)
    {
        push_recog_match(
            &mut observations,
            observed_ns,
            RecogService::SmbVersion,
            smb,
        );
    }
    if context.transport_protocol == "udp"
        && has_port(context, 161)
        && let Some(snmp) = first_text_line(payload)
    {
        push_recog_match(
            &mut observations,
            observed_ns,
            RecogService::SnmpBanner,
            snmp,
        );
    }
    if has_port(context, 5060)
        && let Some(sip) = sip_banner(payload)
    {
        push_recog_match(&mut observations, observed_ns, RecogService::SipBanner, sip);
    }
    if context.transport_protocol == "tcp"
        && has_port(context, 3389)
        && let Some(rdp) = first_text_line(payload)
    {
        push_recog_match(&mut observations, observed_ns, RecogService::RdpBanner, rdp);
    }
    if has_port(context, 53)
        && let Some(dns_version) = dns_version_bind_banner(payload)
    {
        push_recog_match(
            &mut observations,
            observed_ns,
            RecogService::DnsVersion,
            dns_version,
        );
    }

    observations
}

fn push_recog_match(
    observations: &mut Vec<RecogObservation>,
    observed_ns: u64,
    service: RecogService,
    banner: &str,
) {
    if let Some(label) = recog::match_recog(service, banner) {
        observations.push(RecogObservation {
            service,
            label,
            observed_ns,
        });
    }
}

fn has_port(context: DpiPayloadContext, port: u16) -> bool {
    context.source_port == port || context.destination_port == port
}

fn http_response_server_banner(payload: &[u8]) -> Option<&str> {
    let headers = http_text_headers(payload)?;
    if !headers.first_line.starts_with("HTTP/") {
        return None;
    }
    header_value_ref(headers.headers, "server")
}

fn sip_banner(payload: &[u8]) -> Option<&str> {
    let headers = http_text_headers(payload)?;
    if !headers.first_line.starts_with("SIP/2.0") && !headers.first_line.ends_with(" SIP/2.0") {
        return None;
    }

    header_value_ref(headers.headers, "server")
        .or_else(|| header_value_ref(headers.headers, "user-agent"))
}

struct TextHeaders<'a> {
    first_line: &'a str,
    headers: &'a str,
}

fn http_text_headers(payload: &[u8]) -> Option<TextHeaders<'_>> {
    let text = std::str::from_utf8(payload).ok()?;
    let end = text.find("\r\n\r\n").or_else(|| text.find("\n\n"))?;
    let head = &text[..end];
    let (first_line, headers) = head.split_once('\n').unwrap_or((head, ""));
    Some(TextHeaders {
        first_line: first_line.trim_end_matches('\r'),
        headers,
    })
}

fn header_value_ref<'a>(headers: &'a str, name: &str) -> Option<&'a str> {
    headers
        .lines()
        .filter_map(|line| line.trim_end_matches('\r').split_once(':'))
        .find(|(header_name, _value)| header_name.eq_ignore_ascii_case(name))
        .map(|(_header_name, value)| value.trim())
        .filter(|value| !value.is_empty())
}

fn ssh_banner(payload: &[u8]) -> Option<&str> {
    let line = first_text_line(payload)?;
    line.strip_prefix("SSH-2.0-")
        .or_else(|| line.strip_prefix("SSH-1.99-"))
        .or_else(|| line.strip_prefix("SSH-1.5-"))
        .or(Some(line))
}

fn status_line_banner(payload: &[u8]) -> Option<&str> {
    let line = first_text_line(payload)?;
    let Some(rest) = line.get(3..) else {
        return Some(line);
    };
    if line
        .as_bytes()
        .get(..3)
        .is_some_and(|code| code.iter().all(u8::is_ascii_digit))
    {
        Some(rest.trim_start())
    } else {
        Some(line)
    }
}

fn first_text_line(payload: &[u8]) -> Option<&str> {
    let text = std::str::from_utf8(payload).ok()?;
    text.lines()
        .next()
        .map(str::trim)
        .filter(|line| !line.is_empty())
}

fn dns_version_bind_banner(payload: &[u8]) -> Option<&str> {
    let message = dns_message_slice(payload)?;
    if message.len() < 12 {
        return None;
    }
    let qdcount = u16::from_be_bytes([message[4], message[5]]) as usize;
    let ancount = u16::from_be_bytes([message[6], message[7]]) as usize;
    if ancount == 0 {
        return None;
    }

    let mut offset = 12;
    for _ in 0..qdcount {
        skip_dns_name(message, &mut offset)?;
        offset = offset.checked_add(4)?;
        if offset > message.len() {
            return None;
        }
    }

    for _ in 0..ancount {
        skip_dns_name(message, &mut offset)?;
        if offset + 10 > message.len() {
            return None;
        }
        let rr_type = u16::from_be_bytes([message[offset], message[offset + 1]]);
        let rr_class = u16::from_be_bytes([message[offset + 2], message[offset + 3]]);
        offset += 8;
        let rdlen = u16::from_be_bytes([message[offset], message[offset + 1]]) as usize;
        offset += 2;
        if offset + rdlen > message.len() {
            return None;
        }
        if rr_type == 16 && rr_class == 3 && rdlen > 1 {
            let txt_len = usize::from(message[offset]);
            if txt_len < rdlen {
                return std::str::from_utf8(&message[offset + 1..offset + 1 + txt_len]).ok();
            }
        }
        offset += rdlen;
    }

    None
}

fn dns_message_slice(payload: &[u8]) -> Option<&[u8]> {
    if payload.len() >= 14 {
        let tcp_len = u16::from_be_bytes([payload[0], payload[1]]) as usize;
        if tcp_len + 2 <= payload.len() && tcp_len >= 12 {
            return payload.get(2..2 + tcp_len);
        }
    }
    Some(payload)
}

fn skip_dns_name(message: &[u8], offset: &mut usize) -> Option<()> {
    let mut jumps = 0usize;
    loop {
        let len = *message.get(*offset)?;
        if len & 0xc0 == 0xc0 {
            *offset = offset.checked_add(2)?;
            return Some(());
        }
        *offset = offset.checked_add(1)?;
        if len == 0 {
            return Some(());
        }
        if len & 0xc0 != 0 || jumps > message.len() {
            return None;
        }
        *offset = offset.checked_add(usize::from(len))?;
        if *offset > message.len() {
            return None;
        }
        jumps += 1;
    }
}

#[cfg(target_os = "linux")]
#[allow(dead_code)]
const TCP_SYN_SIGNATURES_MAP: &str = "tcp_syn_signatures";

#[allow(dead_code)]
fn license_clean_p0f_event(
    ip: IpAddr,
    interface_name: &str,
    observed_at_unix_nano: i64,
    p0f_signature: String,
    matched: P0fMatch,
) -> FingerprintEvent {
    license_clean_p0f_event_with_accumulated(
        ip,
        interface_name,
        observed_at_unix_nano,
        p0f_signature,
        matched,
        None,
    )
}

#[allow(dead_code)]
fn license_clean_p0f_event_with_accumulated(
    ip: IpAddr,
    interface_name: &str,
    observed_at_unix_nano: i64,
    p0f_signature: String,
    matched: P0fMatch,
    accumulated: Option<AccumulatedFingerprint>,
) -> FingerprintEvent {
    let ja4_observation = accumulated
        .as_ref()
        .and_then(|fingerprint| fingerprint.ja4.as_ref())
        .map(|signature| {
            auxiliary_observation(FingerprintSignal::Ja4, signature.clone(), &matched)
        });
    let hassh_observation = accumulated
        .as_ref()
        .and_then(|fingerprint| fingerprint.hassh.as_ref())
        .map(|pair| {
            auxiliary_observation(FingerprintSignal::Hassh, pair.client.md5.clone(), &matched)
        });
    let recog_observations = accumulated
        .as_ref()
        .map(recog_auxiliary_observations)
        .unwrap_or_default();
    let os_match = os_matcher::evaluate(OsMatchInput {
        p0f: Some(P0fObservation {
            signature: p0f_signature,
            matched,
        }),
        muonfp: None,
        ja4: ja4_observation.clone(),
        hassh: hassh_observation.clone(),
        recog: recog_observations,
        satori: Vec::new(),
    })
    .expect("p0f observation is present");
    let ja4 = accumulated
        .as_ref()
        .and_then(|fingerprint| fingerprint.ja4.clone())
        .unwrap_or_default();
    let hassh = accumulated
        .as_ref()
        .and_then(|fingerprint| {
            fingerprint
                .hassh
                .as_ref()
                .map(|pair| pair.client.md5.clone())
        })
        .unwrap_or_default();
    let hassh_server = accumulated
        .as_ref()
        .and_then(|fingerprint| {
            fingerprint
                .hassh
                .as_ref()
                .map(|pair| pair.server.md5.clone())
        })
        .unwrap_or_default();
    let recog_http = recog_proto_match(accumulated.as_ref(), RecogService::HttpServer);
    let recog_ssh = recog_proto_match(accumulated.as_ref(), RecogService::SshBanner);
    let recog_smb = recog_proto_match(accumulated.as_ref(), RecogService::SmbVersion);
    let recog_ftp = recog_proto_match(accumulated.as_ref(), RecogService::FtpBanner);
    let recog_smtp = recog_proto_match(accumulated.as_ref(), RecogService::SmtpBanner);
    let recog_telnet = recog_proto_match(accumulated.as_ref(), RecogService::TelnetBanner);
    let recog_snmp = recog_proto_match(accumulated.as_ref(), RecogService::SnmpBanner);
    let recog_sip = recog_proto_match(accumulated.as_ref(), RecogService::SipBanner);
    let recog_rdp = recog_proto_match(accumulated.as_ref(), RecogService::RdpBanner);
    let recog_dns = recog_proto_match(accumulated.as_ref(), RecogService::DnsVersion);
    let http_observed = recog_http.is_some();
    let ssh_observed = recog_ssh.is_some();
    let smb_observed = recog_smb.is_some();
    let dns_observed = recog_dns.is_some();
    let sip_observed = recog_sip.is_some();
    license_clean_event(
        ip,
        interface_name,
        observed_at_unix_nano,
        LicenseCleanFingerprint {
            p0f_signature: os_match.p0f_signature.clone().unwrap_or_default(),
            p0f_match: os_match
                .p0f_label
                .as_ref()
                .map(|label| P0fFingerprintMatch {
                    label: label.raw.clone(),
                    name: label.name.clone(),
                    version_flavor: label.flavor.clone().unwrap_or_default(),
                    os_family: os_matcher::family_from_p0f_label(label),
                }),
            ja4,
            ja4_match: ja4_observation.as_ref().map(proto_fingerprint_match),
            hassh,
            hassh_server,
            hassh_match: hassh_observation.as_ref().map(proto_fingerprint_match),
            os_match: Some(proto_os_match(&os_match)),
            agreement_count: os_match.agreement_count,
            muonfp: None,
            recog_http,
            recog_ssh,
            recog_smb,
            recog_ftp,
            recog_smtp,
            recog_telnet,
            recog_snmp,
            recog_sip,
            recog_rdp,
            recog_dns,
            recog_ntp: None,
            satori_matches: Vec::new(),
            tcp_observed: true,
            ja4_observed: ja4_observation.is_some(),
            hassh_observed: hassh_observation.is_some(),
            dhcp_observed: false,
            dhcpv6_observed: false,
            http_observed,
            ssh_observed,
            smb_observed,
            dns_observed,
            icmp_observed: false,
            ntp_observed: false,
            sip_observed,
        },
    )
}

fn recog_auxiliary_observations(
    fingerprint: &AccumulatedFingerprint,
) -> Vec<os_matcher::FingerprintObservation> {
    fingerprint
        .recog_matches
        .iter()
        .filter_map(|observation| {
            let os_family = observation.label.os_family.as_ref()?.trim();
            if os_family.is_empty() {
                return None;
            }

            Some(os_matcher::FingerprintObservation {
                signal: recog_signal(observation.service),
                signature: format!("{}:{}", observation.label.source, observation.label.pattern),
                os_family: os_family.to_string(),
                name: observation
                    .label
                    .os_product
                    .clone()
                    .or_else(|| observation.label.product.clone())
                    .or_else(|| observation.label.vendor.clone())
                    .unwrap_or_else(|| "unknown".to_string()),
                version_range: observation
                    .label
                    .os_version
                    .clone()
                    .or_else(|| observation.label.version.clone()),
            })
        })
        .collect()
}

fn recog_signal(service: RecogService) -> FingerprintSignal {
    match service {
        RecogService::HttpServer => FingerprintSignal::RecogHttp,
        RecogService::SshBanner => FingerprintSignal::RecogSsh,
        RecogService::SmbVersion => FingerprintSignal::RecogSmb,
        RecogService::FtpBanner => FingerprintSignal::RecogFtp,
        RecogService::SmtpBanner => FingerprintSignal::RecogSmtp,
        RecogService::TelnetBanner => FingerprintSignal::RecogTelnet,
        RecogService::SnmpBanner => FingerprintSignal::RecogSnmp,
        RecogService::SipBanner => FingerprintSignal::RecogSip,
        RecogService::RdpBanner => FingerprintSignal::RecogRdp,
        RecogService::DnsVersion => FingerprintSignal::RecogDns,
        RecogService::NtpReadvar => FingerprintSignal::RecogNtp,
    }
}

fn recog_proto_match(
    fingerprint: Option<&AccumulatedFingerprint>,
    service: RecogService,
) -> Option<RecogFingerprintMatch> {
    let label = &fingerprint?
        .recog_matches
        .iter()
        .find(|observation| observation.service == service)?
        .label;

    Some(RecogFingerprintMatch {
        product: label
            .product
            .clone()
            .or_else(|| label.hardware_product.clone())
            .or_else(|| label.vendor.clone())
            .unwrap_or_default(),
        version: label
            .version
            .clone()
            .or_else(|| label.os_version.clone())
            .unwrap_or_default(),
        os_family: label.os_family.clone().unwrap_or_default(),
    })
}

fn auxiliary_observation(
    signal: FingerprintSignal,
    signature: String,
    matched: &P0fMatch,
) -> os_matcher::FingerprintObservation {
    os_matcher::FingerprintObservation {
        signal,
        signature,
        os_family: os_matcher::family_from_p0f_label(&matched.label),
        name: matched.label.name.clone(),
        version_range: matched.label.flavor.clone(),
    }
}

// Raw TCP-SYN observation decoded from the tcp_syn_signatures ring buffer. The
// p0f signature string is built from these fields in userspace (see
// crate::p0f_encode) rather than in the eBPF program.
#[allow(dead_code)]
#[derive(Clone, Debug)]
pub struct TcpSynRingRecord {
    pub version: u16,
    pub ip_version: u16,
    pub ttl: u8,
    pub window_scale: u8,
    pub options_len: u8,
    pub payload_class: u8,
    pub source_endpoint: u8,
    pub window_size: u16,
    pub mss: u16,
    pub quirks: u32,
    pub ifindex: u32,
    pub observed_ns: u64,
    pub flow_key: FlowKey,
    pub options_layout: [u8; 32],
    pub isn: u32,
}

impl TcpSynRingRecord {
    // Build the canonical p0f signature string from the raw SYN fields. The
    // encoder is allocation-free and ASCII-only, so UTF-8 decoding is total.
    fn p0f_signature(&self) -> String {
        let mut out = [0u8; crate::p0f_encode::P0F_SIGNATURE_MAX_LEN];
        let len = crate::p0f_encode::encode(
            &mut out,
            self.ip_version,
            self.ttl,
            self.window_size,
            self.mss,
            &self.options_layout,
            self.options_len,
            self.window_scale,
            self.payload_class,
            self.quirks,
        ) as usize;
        String::from_utf8_lossy(&out[..len]).into_owned()
    }
}

#[allow(dead_code)]
pub struct P0fSignatureEngine {
    matcher: P0fMatcher,
}

#[allow(dead_code)]
impl P0fSignatureEngine {
    pub fn bundled() -> anyhow::Result<Self> {
        Ok(Self {
            matcher: P0fMatcher::bundled()?,
        })
    }

    pub fn event_from_ring_record(
        &self,
        interface_name: &str,
        record: &TcpSynRingRecord,
    ) -> Option<FingerprintEvent> {
        let syn = self.published_syn(interface_name, record)?;
        Some(syn.event(record.observed_ns.min(i64::MAX as u64) as i64, None))
    }

    fn published_syn(
        &self,
        interface_name: &str,
        record: &TcpSynRingRecord,
    ) -> Option<PublishedSyn> {
        if record.version != EVENT_VERSION {
            log::warn!(
                "dropping unsupported tcp syn signature record version {}",
                record.version
            );
            return None;
        }

        let p0f_signature = record.p0f_signature();

        let matched = match self.matcher.match_signature(&p0f_signature) {
            Ok(Some(matched)) => matched,
            Ok(None) => return None,
            Err(error) => {
                log::warn!("failed to match p0f signature {p0f_signature:?}: {error}");
                return None;
            }
        };
        let source_ip = source_ip_from_flow_key(&record.flow_key, record.source_endpoint)?;
        Some(PublishedSyn {
            isn: record.isn,
            source_ip,
            interface_name: interface_name.to_owned(),
            p0f_signature,
            matched,
            evidence: None,
        })
    }

    fn syn_publication(
        &self,
        interface_name: &str,
        record: &TcpSynRingRecord,
        accumulator: &FingerprintAccumulator,
        policy_for: impl Fn(IpAddr) -> FingerprintPolicy,
    ) -> Option<FingerprintPublication> {
        let key = (record.ifindex, record.flow_key, record.source_endpoint);
        accumulator.begin_connection(key, record.isn, record.observed_ns);
        let syn = self.published_syn(interface_name, record)?;
        let (accumulated, version) = accumulator.snapshot(&key, record.observed_ns);
        let policy = policy_for(syn.source_ip);
        let event = syn.event(
            record.observed_ns.min(i64::MAX as u64) as i64,
            accumulated.map(|accumulated| accumulated.restricted(policy.evidence())),
        );
        Some(FingerprintPublication {
            key,
            syn,
            version,
            policy,
            event,
        })
    }

    pub fn event_from_ring_bytes(
        &self,
        interface_name: &str,
        bytes: &[u8],
    ) -> Option<FingerprintEvent> {
        self.event_from_ring_record(interface_name, &parse_tcp_syn_ring_record(bytes)?)
    }
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn normalize_syn_record_clock(
    mut record: TcpSynRingRecord,
    monotonic_now_ns: u64,
    wall_now_ns: i64,
) -> TcpSynRingRecord {
    record.observed_ns =
        crate::census::wall_nanos_from_monotonic(record.observed_ns, monotonic_now_ns, wall_now_ns)
            .max(0) as u64;
    record
}

#[cfg(target_os = "linux")]
#[allow(dead_code)]
pub struct P0fSignatureRuntime {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

#[cfg(target_os = "linux")]
#[allow(dead_code)]
impl P0fSignatureRuntime {
    pub fn start_from_ebpf(
        interface_name: impl Into<String>,
        ebpf: &mut aya::Ebpf,
        tx: broadcast::Sender<FingerprintEvent>,
        gate: Arc<Mutex<FingerprintEventGate>>,
        accumulator: FingerprintAccumulator,
        metrics: Metrics,
    ) -> Result<Self> {
        let map = ebpf
            .take_map(TCP_SYN_SIGNATURES_MAP)
            .ok_or_else(|| anyhow::anyhow!("{TCP_SYN_SIGNATURES_MAP} map is missing"))?;
        let mut consumer = P0fSignatureConsumer {
            interface_name: interface_name.into(),
            engine: P0fSignatureEngine::bundled()?,
            ring: aya::maps::RingBuf::try_from(map)?,
        };
        let stop = Arc::new(AtomicBool::new(false));
        let stop_worker = Arc::clone(&stop);
        let thread = thread::Builder::new()
            .name("netprobe-p0f-signature-ring".to_owned())
            .spawn(move || {
                while !stop_worker.load(Ordering::Relaxed) {
                    if consumer.poll_once(&tx, &gate, &metrics, &accumulator) == 0 {
                        thread::sleep(P0F_RING_IDLE_SLEEP);
                    }
                }
            })?;

        Ok(Self {
            stop,
            thread: Some(thread),
        })
    }
}

#[cfg(target_os = "linux")]
impl Drop for P0fSignatureRuntime {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take()
            && thread.join().is_err()
        {
            log::warn!("p0f signature ring thread panicked during shutdown");
        }
    }
}

#[cfg(target_os = "linux")]
struct P0fSignatureConsumer {
    interface_name: String,
    engine: P0fSignatureEngine,
    ring: aya::maps::RingBuf<aya::maps::MapData>,
}

#[cfg(target_os = "linux")]
impl P0fSignatureConsumer {
    fn poll_once(
        &mut self,
        tx: &broadcast::Sender<FingerprintEvent>,
        gate: &Arc<Mutex<FingerprintEventGate>>,
        metrics: &Metrics,
        accumulator: &FingerprintAccumulator,
    ) -> usize {
        let monotonic_now_ns = crate::census::runtime::monotonic_now_ns();
        let wall_now_ns = crate::census::runtime::wall_now_ns();
        let mut processed = 0usize;
        while processed < P0F_RING_MAX_RECORDS_PER_POLL {
            let Some(item) = self.ring.next() else {
                break;
            };
            processed += 1;
            let Some(record) = parse_tcp_syn_ring_record(item.as_ref()) else {
                continue;
            };
            let record = normalize_syn_record_clock(record, monotonic_now_ns, wall_now_ns);
            publish_syn_record(
                &self.engine,
                &self.interface_name,
                &record,
                accumulator,
                tx,
                gate,
                metrics,
            );
        }

        processed + publish_pending_enrichments(accumulator, tx, gate, metrics)
    }
}

#[cfg(target_os = "linux")]
fn fingerprint_policy_for(
    gate: &Arc<Mutex<FingerprintEventGate>>,
    ip: IpAddr,
) -> FingerprintPolicy {
    gate.lock()
        .expect("fingerprint event gate lock poisoned")
        .policy(&ip.to_string())
}

#[cfg(target_os = "linux")]
fn publish_syn_record(
    engine: &P0fSignatureEngine,
    interface_name: &str,
    record: &TcpSynRingRecord,
    accumulator: &FingerprintAccumulator,
    tx: &broadcast::Sender<FingerprintEvent>,
    gate: &Arc<Mutex<FingerprintEventGate>>,
    metrics: &Metrics,
) -> bool {
    let Some(publication) = engine.syn_publication(interface_name, record, accumulator, |ip| {
        fingerprint_policy_for(gate, ip)
    }) else {
        return false;
    };
    let Some(event) = gate
        .lock()
        .expect("fingerprint event gate lock poisoned")
        .admit(&publication.policy, publication.event, true)
    else {
        return false;
    };
    if !send_fingerprint_event(event.clone(), tx, metrics) {
        return false;
    }
    gate.lock()
        .expect("fingerprint event gate lock poisoned")
        .record_emitted(&publication.policy, &event);
    let mut syn = publication.syn;
    syn.evidence = event.evidence;
    accumulator.mark_published(
        publication.key,
        syn,
        publication.version,
        record.observed_ns,
    );
    true
}

#[cfg(target_os = "linux")]
fn publish_pending_enrichments(
    accumulator: &FingerprintAccumulator,
    tx: &broadcast::Sender<FingerprintEvent>,
    gate: &Arc<Mutex<FingerprintEventGate>>,
    metrics: &Metrics,
) -> usize {
    let (publications, drops) =
        accumulator.pending_enrichments(|ip| fingerprint_policy_for(gate, ip));
    if drops.expired > 0 {
        metrics.inc_fingerprint_events_dropped("enrichment_expired", drops.expired);
    }
    if drops.capacity > 0 {
        metrics.inc_fingerprint_events_dropped("accumulator_full", drops.capacity);
    }
    let mut emitted = 0usize;
    for publication in publications {
        let Some(event) = gate
            .lock()
            .expect("fingerprint event gate lock poisoned")
            .admit(&publication.policy, publication.event, false)
        else {
            continue;
        };
        let evidence = event.evidence.clone();
        let observed_ns = event.observed_at_unix_nano.max(0) as u64;
        if !send_fingerprint_event(event, tx, metrics) {
            continue;
        }
        let mut syn = publication.syn;
        syn.evidence = evidence;
        accumulator.mark_published(publication.key, syn, publication.version, observed_ns);
        emitted += 1;
    }
    emitted
}

#[cfg(target_os = "linux")]
fn send_fingerprint_event(
    event: FingerprintEvent,
    tx: &broadcast::Sender<FingerprintEvent>,
    metrics: &Metrics,
) -> bool {
    metrics.inc_fingerprint_events();
    if tx.send(event).is_err() {
        metrics.inc_fingerprint_events_dropped("no_receiver", 1);
        false
    } else {
        true
    }
}

// Decode a TcpSynSignatureRecord (eBPF #[repr(C)], 112 bytes) from raw ring
// bytes. Field offsets mirror the explicit-padding layout in
// rust/netprobe/ebpf/src/lib.rs; keep them in sync.
#[allow(dead_code)]
fn parse_tcp_syn_ring_record(bytes: &[u8]) -> Option<TcpSynRingRecord> {
    if bytes.len() != TCP_SYN_RING_RECORD_LEN {
        return None;
    }

    let version = u16::from_ne_bytes(bytes.get(0..2)?.try_into().ok()?);
    let ip_version = u16::from_ne_bytes(bytes.get(2..4)?.try_into().ok()?);
    let ttl = *bytes.get(4)?;
    let window_scale = *bytes.get(5)?;
    let options_len = *bytes.get(6)?;
    let payload_class = *bytes.get(7)?;
    let source_endpoint = *bytes.get(8)?;
    // bytes[9] = reserved0 pad
    let window_size = u16::from_ne_bytes(bytes.get(10..12)?.try_into().ok()?);
    let mss = u16::from_ne_bytes(bytes.get(12..14)?.try_into().ok()?);
    // bytes[14..16] = reserved1 pad
    let quirks = u32::from_ne_bytes(bytes.get(16..20)?.try_into().ok()?);
    let ifindex = u32::from_ne_bytes(bytes.get(20..24)?.try_into().ok()?);
    let observed_ns = u64::from_ne_bytes(bytes.get(24..32)?.try_into().ok()?);
    let flow_key = parse_flow_key(bytes.get(32..72)?)?;
    let mut options_layout = [0u8; 32];
    options_layout.copy_from_slice(bytes.get(72..104)?);
    let isn = u32::from_ne_bytes(bytes.get(104..108)?.try_into().ok()?);

    Some(TcpSynRingRecord {
        version,
        ip_version,
        ttl,
        window_scale,
        options_len,
        payload_class,
        source_endpoint,
        window_size,
        mss,
        quirks,
        ifindex,
        observed_ns,
        flow_key,
        options_layout,
        isn,
    })
}

#[allow(dead_code)]
fn parse_flow_key(bytes: &[u8]) -> Option<FlowKey> {
    if bytes.len() != 40 {
        return None;
    }

    Some(FlowKey {
        address_family: u16::from_ne_bytes(bytes.get(0..2)?.try_into().ok()?),
        transport_protocol: u16::from_ne_bytes(bytes.get(2..4)?.try_into().ok()?),
        endpoint_a_port: u16::from_ne_bytes(bytes.get(4..6)?.try_into().ok()?),
        endpoint_b_port: u16::from_ne_bytes(bytes.get(6..8)?.try_into().ok()?),
        endpoint_a_addr: bytes.get(8..24)?.try_into().ok()?,
        endpoint_b_addr: bytes.get(24..40)?.try_into().ok()?,
    })
}

#[allow(dead_code)]
fn source_ip_from_flow_key(flow_key: &FlowKey, source_endpoint: u8) -> Option<IpAddr> {
    let bytes = match source_endpoint {
        FLOW_ENDPOINT_A => flow_key.endpoint_a_addr,
        FLOW_ENDPOINT_B => flow_key.endpoint_b_addr,
        _ => return None,
    };

    match flow_key.address_family {
        AF_INET => Some(IpAddr::V4(Ipv4Addr::new(
            bytes[0], bytes[1], bytes[2], bytes[3],
        ))),
        AF_INET6 => Some(IpAddr::V6(Ipv6Addr::from(bytes))),
        _ => None,
    }
}

#[allow(dead_code)]
fn license_clean_event(
    ip: IpAddr,
    interface_name: &str,
    observed_at_unix_nano: i64,
    fingerprint: LicenseCleanFingerprint,
) -> FingerprintEvent {
    FingerprintEvent {
        ip: ip.to_string(),
        profile_id: String::new(),
        interface_name: interface_name.to_string(),
        observed_at_unix_nano,
        evidence: Some(fingerprint_event::Evidence::LicenseClean(fingerprint)),
    }
}

#[allow(dead_code)]
fn proto_os_match(os_match: &os_matcher::OsMatch) -> ProtoOsMatch {
    ProtoOsMatch {
        name: os_match.name.clone(),
        version_range: os_match.version_range.clone().unwrap_or_default(),
        os_family: os_match.os_family.clone(),
        confidence: os_match.confidence,
        disagreements: os_match
            .disagreements
            .iter()
            .map(proto_disagreement)
            .collect(),
    }
}

#[allow(dead_code)]
fn proto_fingerprint_match(observation: &os_matcher::FingerprintObservation) -> FingerprintMatch {
    FingerprintMatch {
        name: observation.name.clone(),
        version_range: observation.version_range.clone().unwrap_or_default(),
        os_family: observation.os_family.clone(),
    }
}

#[allow(dead_code)]
fn proto_disagreement(disagreement: &SignalDisagreement) -> FingerprintDisagreement {
    FingerprintDisagreement {
        signal: signal_name(disagreement.signal).to_string(),
        signature: disagreement.signature.clone(),
        observed_family: disagreement.observed_family.clone(),
        observed_name: disagreement.observed_name.clone(),
        version_range: disagreement.version_range.clone().unwrap_or_default(),
    }
}

#[allow(dead_code)]
fn signal_name(signal: FingerprintSignal) -> &'static str {
    match signal {
        FingerprintSignal::MuonFp => "muonfp",
        FingerprintSignal::Ja4 => "ja4",
        FingerprintSignal::Hassh => "hassh",
        FingerprintSignal::RecogHttp => "recog_http",
        FingerprintSignal::RecogSsh => "recog_ssh",
        FingerprintSignal::RecogSmb => "recog_smb",
        FingerprintSignal::RecogFtp => "recog_ftp",
        FingerprintSignal::RecogSmtp => "recog_smtp",
        FingerprintSignal::RecogTelnet => "recog_telnet",
        FingerprintSignal::RecogSnmp => "recog_snmp",
        FingerprintSignal::RecogSip => "recog_sip",
        FingerprintSignal::RecogRdp => "recog_rdp",
        FingerprintSignal::RecogDns => "recog_dns",
        FingerprintSignal::RecogNtp => "recog_ntp",
        FingerprintSignal::SatoriTcp => "satori_tcp",
        FingerprintSignal::SatoriDhcp => "satori_dhcp",
        FingerprintSignal::SatoriHttp => "satori_http",
        FingerprintSignal::SatoriSsh => "satori_ssh",
        FingerprintSignal::SatoriSmb => "satori_smb",
        FingerprintSignal::SatoriSsl => "satori_ssl",
        FingerprintSignal::SatoriDns => "satori_dns",
        FingerprintSignal::SatoriIcmp => "satori_icmp",
        FingerprintSignal::SatoriNtp => "satori_ntp",
        FingerprintSignal::SatoriSip => "satori_sip",
    }
}

#[cfg(test)]
mod p0f_ring_tests {
    use super::{
        AF_INET, DpiPayloadContext, FLOW_ENDPOINT_A, FLOW_ENDPOINT_B, FingerprintAccumulator,
        P0fSignatureEngine, parse_tcp_syn_ring_record, source_ip_from_flow_key,
    };
    use crate::af_xdp_classifier::FlowKey;

    // eBPF producer wire contract: size_of::<TcpSynSignatureRecord>() == 112
    // (rust/netprobe/ebpf/src/lib.rs).
    const WIRE_TCP_SYN_RECORD_LEN: usize = 112;
    // eBPF producer wire contract: EVENT_VERSION = 1 (rust/netprobe/ebpf/src/lib.rs).
    const WIRE_EVENT_VERSION: u16 = 1;
    use crate::proto::netprobe::fingerprint_event;
    use crate::recog::RecogService;
    use crate::runtime_config::FingerprintPolicy;
    use std::net::{IpAddr, Ipv4Addr};

    // Interface index the synthetic SYN records and payloads are observed on.
    const TAP_IFINDEX: u32 = 2;
    // Initial sequence numbers of two successive connections on one tuple.
    const FIRST_ISN: u32 = 0x1000_0001;
    const SECOND_ISN: u32 = 0x2000_0002;

    // p0f quirk bits mirrored from the eBPF TCP_SYN_QUIRK_* constants.
    const QUIRK_DF: u32 = 1 << 1;
    const QUIRK_ID_PLUS: u32 = 1 << 2;

    // Canonical p0f signature the Linux fixture fields encode to.
    const LINUX_P0F_SIGNATURE: &str = "4:64:0:1460:29200,10:mss,sok,ts,nop,ws:df,id+:0";

    #[test]
    fn parses_tcp_syn_ring_record_and_encodes_p0f_in_userspace() {
        let bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_B);

        let record = parse_tcp_syn_ring_record(&bytes).unwrap();

        assert_eq!(record.version, WIRE_EVENT_VERSION);
        assert_eq!(record.observed_ns, 123);
        assert_eq!(record.source_endpoint, FLOW_ENDPOINT_B);
        assert_eq!(
            source_ip_from_flow_key(&record.flow_key, record.source_endpoint),
            Some(IpAddr::V4(Ipv4Addr::new(198, 51, 100, 20)))
        );
        // The p0f signature is built in userspace from the raw SYN fields.
        assert_eq!(record.p0f_signature(), LINUX_P0F_SIGNATURE);
    }

    #[test]
    fn rejects_wrong_length_tcp_syn_ring_record() {
        assert!(parse_tcp_syn_ring_record(&[0; WIRE_TCP_SYN_RECORD_LEN - 1]).is_none());
        assert!(parse_tcp_syn_ring_record(&[0; WIRE_TCP_SYN_RECORD_LEN + 1]).is_none());
    }

    #[test]
    fn unsupported_tcp_syn_record_version_produces_no_event() {
        let mut bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_B);
        bytes[0..2].copy_from_slice(&2u16.to_ne_bytes());
        let engine = P0fSignatureEngine::bundled().unwrap();

        assert!(engine.event_from_ring_bytes("eth0", &bytes).is_none());
    }

    #[test]
    fn builds_license_clean_event_from_tcp_syn_ring_record() {
        let bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_B);
        let engine = P0fSignatureEngine::bundled().unwrap();

        let event = engine.event_from_ring_bytes("eth0", &bytes).unwrap();

        assert_eq!(event.ip, "198.51.100.20");
        assert_eq!(event.interface_name, "eth0");
        assert_eq!(event.observed_at_unix_nano, 123);
        let Some(fingerprint_event::Evidence::LicenseClean(fingerprint)) = event.evidence else {
            panic!("expected license-clean fingerprint");
        };
        assert_eq!(fingerprint.p0f_signature, LINUX_P0F_SIGNATURE);
        assert_eq!(
            fingerprint
                .p0f_match
                .as_ref()
                .map(|matched| matched.name.as_str()),
            Some("Linux")
        );
        assert!(fingerprint.ja4.is_empty());
        assert!(fingerprint.hassh.is_empty());
    }

    #[test]
    fn enriches_p0f_ring_event_with_accumulated_ja4() {
        let bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_B);
        let record = parse_tcp_syn_ring_record(&bytes).unwrap();
        let accumulator = FingerprintAccumulator::default();
        accumulator.observe_dpi_payload(
            TAP_IFINDEX,
            record.flow_key,
            record.source_endpoint,
            &tls_client_hello_payload(),
            124,
        );
        let engine = P0fSignatureEngine::bundled().unwrap();

        let event = syn_event(&engine, &record, &accumulator);

        let Some(fingerprint_event::Evidence::LicenseClean(fingerprint)) = event.evidence else {
            panic!("expected license-clean fingerprint");
        };
        assert!(!fingerprint.ja4.is_empty());
        assert_eq!(
            fingerprint
                .ja4_match
                .as_ref()
                .map(|matched| matched.os_family.as_str()),
            Some("linux")
        );
        assert_eq!(fingerprint.agreement_count, 2);
        assert!(fingerprint.tcp_observed);
        assert!(fingerprint.ja4_observed);
        assert!(
            fingerprint
                .os_match
                .as_ref()
                .expect("expected OS match")
                .confidence
                > 0.72
        );
    }

    #[test]
    fn enriches_p0f_ring_event_with_accumulated_hassh() {
        let bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_B);
        let record = parse_tcp_syn_ring_record(&bytes).unwrap();
        let accumulator = FingerprintAccumulator::default();
        accumulator.observe_dpi_payload(
            TAP_IFINDEX,
            record.flow_key,
            record.source_endpoint,
            &ssh_kexinit_payload(),
            124,
        );
        let engine = P0fSignatureEngine::bundled().unwrap();

        let event = syn_event(&engine, &record, &accumulator);

        let Some(fingerprint_event::Evidence::LicenseClean(fingerprint)) = event.evidence else {
            panic!("expected license-clean fingerprint");
        };
        assert!(!fingerprint.hassh.is_empty());
        assert!(!fingerprint.hassh_server.is_empty());
        assert_eq!(
            fingerprint
                .hassh_match
                .as_ref()
                .map(|matched| matched.os_family.as_str()),
            Some("linux")
        );
        assert_eq!(fingerprint.agreement_count, 2);
        assert!(
            fingerprint
                .os_match
                .as_ref()
                .expect("expected OS match")
                .confidence
                > 0.72
        );
    }

    #[test]
    fn enriches_p0f_ring_event_with_accumulated_recog_ssh() {
        let bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_B);
        let record = parse_tcp_syn_ring_record(&bytes).unwrap();
        let accumulator = FingerprintAccumulator::default();
        accumulator.observe_dpi_payload_with_context(
            DpiPayloadContext {
                ifindex: TAP_IFINDEX,
                flow_key: record.flow_key,
                source_endpoint: record.source_endpoint,
                source_port: 22,
                destination_port: 51_234,
                transport_protocol: "tcp",
            },
            b"SSH-2.0-OpenSSH_8.9p1 Ubuntu-3ubuntu0.10\r\n",
            124,
        );
        let engine = P0fSignatureEngine::bundled().unwrap();

        let event = syn_event(&engine, &record, &accumulator);

        let Some(fingerprint_event::Evidence::LicenseClean(fingerprint)) = event.evidence else {
            panic!("expected license-clean fingerprint");
        };
        assert_eq!(fingerprint.agreement_count, 2);
        assert!(fingerprint.tcp_observed);
        assert!(fingerprint.ssh_observed);
        assert_eq!(
            fingerprint
                .recog_ssh
                .as_ref()
                .map(|matched| matched.product.as_str()),
            Some("OpenSSH")
        );
        assert!(
            fingerprint
                .os_match
                .as_ref()
                .expect("expected OS match")
                .confidence
                > 0.72
        );
    }

    const WALL_NOW_NS: i64 = 1_700_000_000_000_000_000;
    const SEC_NS: i64 = 1_000_000_000;
    const CLIENT_IP: &str = "198.51.100.20";
    const SERVER_IP: &str = "192.0.2.10";

    fn wall_clock_record(source_endpoint: u8, observed_ago_ns: i64) -> super::TcpSynRingRecord {
        let record = parse_tcp_syn_ring_record(&tcp_syn_record_bytes(source_endpoint)).unwrap();
        let monotonic_now_ns = record.observed_ns + observed_ago_ns as u64;
        super::normalize_syn_record_clock(record, monotonic_now_ns, WALL_NOW_NS)
    }

    fn license_clean(
        event: &crate::proto::netprobe::FingerprintEvent,
    ) -> crate::proto::netprobe::LicenseCleanFingerprint {
        match event.evidence.clone() {
            Some(fingerprint_event::Evidence::LicenseClean(fingerprint)) => fingerprint,
            other => panic!("expected license-clean fingerprint, got {other:?}"),
        }
    }

    #[test]
    fn stale_unix_time_evidence_is_not_inherited_by_a_later_syn() {
        let accumulator = FingerprintAccumulator::default();
        let record = wall_clock_record(FLOW_ENDPOINT_B, 0);
        accumulator.observe_dpi_payload(
            TAP_IFINDEX,
            record.flow_key,
            FLOW_ENDPOINT_B,
            &tls_client_hello_payload(),
            WALL_NOW_NS - 40 * SEC_NS,
        );
        let engine = P0fSignatureEngine::bundled().unwrap();

        let event = syn_event(&engine, &record, &accumulator);

        assert_eq!(event.observed_at_unix_nano, WALL_NOW_NS);
        assert!(license_clean(&event).ja4.is_empty());
    }

    #[cfg(target_os = "linux")]
    mod publication {
        use std::sync::{Arc, Mutex};

        use tokio::sync::broadcast;

        use super::{
            CLIENT_IP, FLOW_ENDPOINT_A, FLOW_ENDPOINT_B, FingerprintAccumulator,
            P0fSignatureEngine, SEC_NS, SECOND_ISN, SERVER_IP, TAP_IFINDEX, WALL_NOW_NS,
            license_clean, ssh_kexinit_payload, tls_client_hello_payload, wall_clock_record,
        };
        use crate::fingerprint::{publish_pending_enrichments, publish_syn_record};
        use crate::proto::netprobe::{
            DeviceBinding, FingerprintConfig, FingerprintEvent, VisibilityAgentConfig,
        };
        use crate::{
            config::Config,
            metrics::Metrics,
            runtime_config::{FingerprintEventGate, RuntimeConfig},
        };

        struct Harness {
            engine: P0fSignatureEngine,
            accumulator: FingerprintAccumulator,
            gate: Arc<Mutex<FingerprintEventGate>>,
            metrics: Metrics,
            tx: broadcast::Sender<FingerprintEvent>,
            rx: Option<broadcast::Receiver<FingerprintEvent>>,
        }

        impl Harness {
            fn new(device_bindings: Vec<DeviceBinding>) -> Self {
                let config = RuntimeConfig::new(&Config::default());
                config
                    .apply(VisibilityAgentConfig {
                        enabled: true,
                        device_bindings,
                        ..Default::default()
                    })
                    .unwrap();
                let (tx, rx) = broadcast::channel(16);
                Self {
                    engine: P0fSignatureEngine::bundled().unwrap(),
                    accumulator: FingerprintAccumulator::default(),
                    gate: Arc::new(Mutex::new(FingerprintEventGate::new(config))),
                    metrics: Metrics::new().unwrap(),
                    tx,
                    rx: Some(rx),
                }
            }

            fn syn(&self, record: &super::super::TcpSynRingRecord) -> bool {
                publish_syn_record(
                    &self.engine,
                    "eth0",
                    record,
                    &self.accumulator,
                    &self.tx,
                    &self.gate,
                    &self.metrics,
                )
            }

            fn enrichments(&self) -> usize {
                publish_pending_enrichments(&self.accumulator, &self.tx, &self.gate, &self.metrics)
            }

            fn drain(&mut self) -> Vec<FingerprintEvent> {
                let mut events = Vec::new();
                while let Some(Ok(event)) = self.rx.as_mut().map(|rx| rx.try_recv()) {
                    events.push(event);
                }
                events
            }

            fn disconnect(&mut self) {
                self.rx = None;
            }

            fn connect(&mut self) {
                self.rx = Some(self.tx.subscribe());
            }

            fn dropped(&self, reason: &str) -> u64 {
                use prometheus::Encoder as _;
                let mut encoded = Vec::new();
                prometheus::TextEncoder::new()
                    .encode(&self.metrics.registry().gather(), &mut encoded)
                    .unwrap();
                let reason_label = format!("reason=\"{reason}\"");
                String::from_utf8(encoded)
                    .unwrap()
                    .lines()
                    .filter(|line| {
                        line.contains("netprobe_events_dropped_total{")
                            && line.contains("stream=\"fingerprint\"")
                            && line.contains(&reason_label)
                    })
                    .map(|line| line.rsplit_once(' ').unwrap().1.parse::<u64>().unwrap())
                    .sum()
            }
        }

        fn client_binding(tls: bool, http: bool, sample_interval_ms: u32) -> DeviceBinding {
            DeviceBinding {
                ip: CLIENT_IP.to_string(),
                profile_id: "profile-1".to_string(),
                fingerprint: Some(FingerprintConfig {
                    tcp: true,
                    tls,
                    http,
                }),
                sample_interval_ms,
                ..Default::default()
            }
        }

        #[test]
        fn enrichment_after_published_syn_is_broadcast_despite_sampling_interval() {
            let mut harness = Harness::new(vec![client_binding(true, true, 60_000)]);
            let record = wall_clock_record(FLOW_ENDPOINT_B, SEC_NS);

            assert!(harness.syn(&record));
            let syn_events = harness.drain();
            assert_eq!(syn_events.len(), 1);
            assert_eq!(syn_events[0].observed_at_unix_nano, WALL_NOW_NS - SEC_NS);
            assert!(license_clean(&syn_events[0]).ja4.is_empty());

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            let enriched = harness.drain();
            assert_eq!(enriched.len(), 1);
            assert_eq!(enriched[0].ip, CLIENT_IP);
            assert_eq!(enriched[0].profile_id, "profile-1");
            assert_eq!(enriched[0].observed_at_unix_nano, WALL_NOW_NS);
            let fingerprint = license_clean(&enriched[0]);
            assert!(fingerprint.ja4_observed);
            assert!(!fingerprint.ja4.is_empty());
            assert!(!fingerprint.hassh_observed);

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS + 1,
            );
            assert_eq!(harness.enrichments(), 0);
            assert!(harness.drain().is_empty());

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &ssh_kexinit_payload(),
                WALL_NOW_NS + 2,
            );
            assert_eq!(harness.enrichments(), 1);
            let enriched = harness.drain();
            let fingerprint = license_clean(&enriched[0]);
            assert!(fingerprint.ja4_observed);
            assert!(fingerprint.hassh_observed);

            let mut second_flow = wall_clock_record(FLOW_ENDPOINT_B, 0);
            second_flow.flow_key.endpoint_a_port = 8443;
            assert!(!harness.syn(&second_flow));
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                second_flow.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS + 3,
            );
            assert_eq!(harness.enrichments(), 0);
            assert!(harness.drain().is_empty());
        }

        #[test]
        fn client_payload_enriches_only_the_client_endpoint_in_either_order() {
            let mut harness = Harness::new(Vec::new());
            let client = wall_clock_record(FLOW_ENDPOINT_B, SEC_NS);
            let server = wall_clock_record(FLOW_ENDPOINT_A, SEC_NS);
            assert!(harness.syn(&client));
            assert!(harness.syn(&server));
            assert_eq!(harness.drain().len(), 2);

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                client.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            let enriched = harness.drain();
            assert_eq!(enriched.len(), 1);
            assert_eq!(enriched[0].ip, CLIENT_IP);
            assert!(!license_clean(&enriched[0]).ja4.is_empty());

            let mut harness = Harness::new(Vec::new());
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                client.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );
            assert!(harness.syn(&server));
            assert!(harness.syn(&client));
            let events = harness.drain();
            assert_eq!(events.len(), 2);
            let server_event = events.iter().find(|event| event.ip == SERVER_IP).unwrap();
            let client_event = events.iter().find(|event| event.ip == CLIENT_IP).unwrap();
            assert!(license_clean(server_event).ja4.is_empty());
            assert!(!license_clean(client_event).ja4.is_empty());
        }

        #[test]
        fn reconnect_on_the_same_tuple_starts_from_fresh_evidence() {
            let mut harness = Harness::new(vec![client_binding(true, true, 60_000)]);
            let first = wall_clock_record(FLOW_ENDPOINT_B, 20 * SEC_NS);
            assert!(harness.syn(&first));
            assert_eq!(harness.drain().len(), 1);
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS - 19 * SEC_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            assert_eq!(harness.drain().len(), 1);

            let retransmitted = wall_clock_record(FLOW_ENDPOINT_B, 18 * SEC_NS);
            assert!(!harness.syn(&retransmitted));
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                &ssh_kexinit_payload(),
                WALL_NOW_NS - 17 * SEC_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            assert_eq!(harness.drain().len(), 1);

            let mut sampled_out = wall_clock_record(FLOW_ENDPOINT_B, 10 * SEC_NS);
            sampled_out.isn = SECOND_ISN;
            assert!(!harness.syn(&sampled_out));
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS - 9 * SEC_NS,
            );
            assert_eq!(harness.enrichments(), 0);
            assert!(harness.drain().is_empty());

            let mut harness = Harness::new(Vec::new());
            assert!(harness.syn(&first));
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS - 19 * SEC_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            harness.drain();
            let mut reconnect = wall_clock_record(FLOW_ENDPOINT_B, 10 * SEC_NS);
            reconnect.isn = SECOND_ISN;
            assert!(harness.syn(&reconnect));
            let events = harness.drain();
            assert_eq!(events.len(), 1);
            assert!(license_clean(&events[0]).ja4.is_empty());
        }

        #[test]
        fn reconnect_payload_processed_before_its_syn_keeps_only_new_evidence() {
            let mut harness = Harness::new(Vec::new());
            let first = wall_clock_record(FLOW_ENDPOINT_B, 20 * SEC_NS);
            assert!(harness.syn(&first));
            harness.drain();
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS - 19 * SEC_NS,
            );
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                super::HTTP_SERVER_RESPONSE,
                WALL_NOW_NS - 19 * SEC_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            let enriched = harness.drain();
            assert!(!license_clean(&enriched[0]).ja4.is_empty());
            assert!(license_clean(&enriched[0]).recog_http.is_some());

            let mut reconnect = wall_clock_record(FLOW_ENDPOINT_B, 10 * SEC_NS);
            reconnect.isn = SECOND_ISN;
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                b"SSH-2.0-OpenSSH_9.9\r\n",
                WALL_NOW_NS - 9 * SEC_NS,
            );
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                first.flow_key,
                FLOW_ENDPOINT_B,
                &ssh_kexinit_payload(),
                WALL_NOW_NS - 9 * SEC_NS,
            );
            assert!(harness.syn(&reconnect));
            let events = harness.drain();
            assert_eq!(events.len(), 1);
            let fingerprint = license_clean(&events[0]);
            assert!(fingerprint.hassh_observed);
            assert!(fingerprint.recog_ssh.is_some());
            assert!(fingerprint.ja4.is_empty());
            assert!(fingerprint.recog_http.is_none());
        }

        #[test]
        fn payload_on_another_interface_never_enriches_the_syn() {
            let mut harness = Harness::new(Vec::new());
            let record = wall_clock_record(FLOW_ENDPOINT_B, SEC_NS);
            assert!(harness.syn(&record));
            assert_eq!(harness.drain().len(), 1);

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX + 1,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );
            assert_eq!(harness.enrichments(), 0);
            assert!(harness.drain().is_empty());

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );
            assert_eq!(harness.enrichments(), 1);
            assert!(!license_clean(&harness.drain()[0]).ja4.is_empty());
        }

        #[test]
        fn undelivered_syn_and_enrichment_stay_eligible_for_later_observations() {
            let mut harness = Harness::new(vec![client_binding(true, true, 60_000)]);
            let record = wall_clock_record(FLOW_ENDPOINT_B, SEC_NS);

            harness.disconnect();
            assert!(!harness.syn(&record));
            assert_eq!(harness.dropped("no_receiver"), 1);
            harness.connect();
            assert!(harness.syn(&record));
            assert_eq!(harness.drain().len(), 1);

            harness.disconnect();
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );
            assert_eq!(harness.enrichments(), 0);
            assert_eq!(harness.dropped("no_receiver"), 2);
            harness.connect();
            assert_eq!(harness.enrichments(), 0);

            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS + 1,
            );
            assert_eq!(harness.enrichments(), 1);
            let enriched = harness.drain();
            assert_eq!(enriched.len(), 1);
            assert!(!license_clean(&enriched[0]).ja4.is_empty());
        }

        #[test]
        fn expired_pending_enrichment_is_counted_as_dropped() {
            let mut harness = Harness::new(Vec::new());
            let record = wall_clock_record(FLOW_ENDPOINT_B, SEC_NS);
            assert!(harness.syn(&record));
            assert_eq!(harness.drain().len(), 1);
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );

            let mut later_flow = record.flow_key;
            later_flow.endpoint_a_port = 8443;
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                later_flow,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS + 31 * SEC_NS,
            );

            assert_eq!(harness.enrichments(), 0);
            assert!(harness.drain().is_empty());
            assert_eq!(harness.dropped("enrichment_expired"), 1);
        }

        #[test]
        fn evidence_rejected_by_a_full_accumulator_is_counted_as_dropped() {
            let mut harness = Harness::new(Vec::new());
            let record = wall_clock_record(FLOW_ENDPOINT_B, SEC_NS);
            for port in 0..=u16::MAX {
                let mut filler = record.flow_key;
                filler.endpoint_a_port = port;
                harness.accumulator.observe_dpi_payload(
                    TAP_IFINDEX,
                    filler,
                    FLOW_ENDPOINT_A,
                    b"SSH-2.0-OpenSSH_9.9\r\n",
                    WALL_NOW_NS - SEC_NS,
                );
            }
            assert_eq!(harness.enrichments(), 0);
            assert_eq!(harness.dropped("accumulator_full"), 0);

            assert!(harness.syn(&record));
            assert_eq!(harness.drain().len(), 1);
            harness.accumulator.observe_dpi_payload(
                TAP_IFINDEX,
                record.flow_key,
                FLOW_ENDPOINT_B,
                &tls_client_hello_payload(),
                WALL_NOW_NS,
            );

            assert_eq!(harness.enrichments(), 0);
            assert!(harness.drain().is_empty());
            assert_eq!(harness.dropped("accumulator_full"), 2);
            assert_eq!(harness.dropped("enrichment_expired"), 0);
        }

        #[test]
        fn disabled_tls_and_http_evidence_is_never_published() {
            for enabled in [true, false] {
                let mut harness = Harness::new(vec![client_binding(enabled, enabled, 0)]);
                let record = wall_clock_record(FLOW_ENDPOINT_B, 2 * SEC_NS);
                harness.accumulator.observe_dpi_payload(
                    TAP_IFINDEX,
                    record.flow_key,
                    FLOW_ENDPOINT_B,
                    &tls_client_hello_payload(),
                    WALL_NOW_NS - SEC_NS,
                );
                harness.accumulator.observe_dpi_payload(
                    TAP_IFINDEX,
                    record.flow_key,
                    FLOW_ENDPOINT_B,
                    super::HTTP_SERVER_RESPONSE,
                    WALL_NOW_NS - SEC_NS,
                );

                assert!(harness.syn(&record));
                let events = harness.drain();
                assert_eq!(events.len(), 1);
                let fingerprint = license_clean(&events[0]);
                assert!(!fingerprint.p0f_signature.is_empty());
                assert_eq!(!fingerprint.ja4.is_empty(), enabled);
                assert_eq!(fingerprint.ja4_observed, enabled);
                assert_eq!(fingerprint.recog_http.is_some(), enabled);
                assert_eq!(fingerprint.http_observed, enabled);

                let mut harness = Harness::new(vec![client_binding(enabled, enabled, 0)]);
                assert!(harness.syn(&record));
                harness.drain();
                harness.accumulator.observe_dpi_payload(
                    TAP_IFINDEX,
                    record.flow_key,
                    FLOW_ENDPOINT_B,
                    &tls_client_hello_payload(),
                    WALL_NOW_NS - SEC_NS,
                );
                harness.accumulator.observe_dpi_payload(
                    TAP_IFINDEX,
                    record.flow_key,
                    FLOW_ENDPOINT_B,
                    super::HTTP_SERVER_RESPONSE,
                    WALL_NOW_NS - SEC_NS,
                );
                harness.accumulator.observe_dpi_payload(
                    TAP_IFINDEX,
                    record.flow_key,
                    FLOW_ENDPOINT_B,
                    &ssh_kexinit_payload(),
                    WALL_NOW_NS,
                );
                assert_eq!(harness.enrichments(), 1);
                let enriched = harness.drain();
                let fingerprint = license_clean(&enriched[0]);
                assert!(fingerprint.hassh_observed);
                assert_eq!(!fingerprint.ja4.is_empty(), enabled);
                assert_eq!(fingerprint.recog_http.is_some(), enabled);
            }
        }
    }

    fn syn_event(
        engine: &P0fSignatureEngine,
        record: &super::TcpSynRingRecord,
        accumulator: &FingerprintAccumulator,
    ) -> crate::proto::netprobe::FingerprintEvent {
        engine
            .syn_publication("eth0", record, accumulator, |_| {
                FingerprintPolicy::permissive()
            })
            .unwrap()
            .event
    }

    #[test]
    fn accumulates_recog_http_server_match_without_payload_bytes() {
        let flow_key = fixture_flow_key(80, 49_152);
        let accumulator = FingerprintAccumulator::default();

        accumulator.observe_dpi_payload_with_context(
            DpiPayloadContext {
                ifindex: TAP_IFINDEX,
                flow_key,
                source_endpoint: FLOW_ENDPOINT_A,
                source_port: 80,
                destination_port: 49_152,
                transport_protocol: "tcp",
            },
            b"HTTP/1.1 200 OK\r\nServer: Apache/2.4.58 (Ubuntu)\r\nContent-Length: 0\r\n\r\n",
            124,
        );

        let snapshot = accumulator
            .snapshot(&(TAP_IFINDEX, flow_key, FLOW_ENDPOINT_A), 124)
            .0
            .expect("expected accumulated Recog match");
        let matched = snapshot
            .recog_matches
            .iter()
            .find(|matched| matched.service == RecogService::HttpServer)
            .expect("expected HTTP-server Recog match");

        assert_eq!(matched.label.product.as_deref(), Some("HTTPD"));
        assert_eq!(matched.label.version.as_deref(), Some("2.4.58"));
        assert!(!format!("{snapshot:?}").contains("HTTP/1.1 200 OK"));
    }

    #[test]
    fn accumulates_recog_ssh_and_ftp_banner_matches() {
        let ssh_flow_key = fixture_flow_key(22, 49_152);
        let ftp_flow_key = fixture_flow_key(21, 49_153);
        let accumulator = FingerprintAccumulator::default();

        accumulator.observe_dpi_payload_with_context(
            DpiPayloadContext {
                ifindex: TAP_IFINDEX,
                flow_key: ssh_flow_key,
                source_endpoint: FLOW_ENDPOINT_A,
                source_port: 22,
                destination_port: 49_152,
                transport_protocol: "tcp",
            },
            b"SSH-2.0-OpenSSH_8.9p1 Ubuntu-3ubuntu0.10\r\n",
            124,
        );
        accumulator.observe_dpi_payload_with_context(
            DpiPayloadContext {
                ifindex: TAP_IFINDEX,
                flow_key: ftp_flow_key,
                source_endpoint: FLOW_ENDPOINT_A,
                source_port: 21,
                destination_port: 49_153,
                transport_protocol: "tcp",
            },
            b"220 foo.bar Microsoft FTP Service (Version 5.0).\r\n",
            124,
        );

        let ssh_snapshot = accumulator
            .snapshot(&(TAP_IFINDEX, ssh_flow_key, FLOW_ENDPOINT_A), 124)
            .0
            .expect("expected SSH Recog match");
        let ftp_snapshot = accumulator
            .snapshot(&(TAP_IFINDEX, ftp_flow_key, FLOW_ENDPOINT_A), 124)
            .0
            .expect("expected FTP Recog match");

        assert_eq!(
            ssh_snapshot
                .recog_matches
                .iter()
                .find(|matched| matched.service == RecogService::SshBanner)
                .and_then(|matched| matched.label.product.as_deref()),
            Some("OpenSSH")
        );
        assert_eq!(
            ftp_snapshot
                .recog_matches
                .iter()
                .find(|matched| matched.service == RecogService::FtpBanner)
                .and_then(|matched| matched.label.os_family.as_deref()),
            Some("Windows")
        );
    }

    #[test]
    fn accumulates_recog_text_banner_services() {
        let accumulator = FingerprintAccumulator::default();
        let cases = [
            (
                fixture_flow_key(23, 49_154),
                DpiPayloadContext {
                    ifindex: TAP_IFINDEX,
                    flow_key: fixture_flow_key(23, 49_154),
                    source_endpoint: FLOW_ENDPOINT_A,
                    source_port: 23,
                    destination_port: 49_154,
                    transport_protocol: "tcp",
                },
                b"Password required, but none set\r\n".as_slice(),
                RecogService::TelnetBanner,
                Some("Cisco"),
            ),
            (
                fixture_flow_key(445, 49_155),
                DpiPayloadContext {
                    ifindex: TAP_IFINDEX,
                    flow_key: fixture_flow_key(445, 49_155),
                    source_endpoint: FLOW_ENDPOINT_A,
                    source_port: 445,
                    destination_port: 49_155,
                    transport_protocol: "tcp",
                },
                b"Samba 4.13.17\r\n".as_slice(),
                RecogService::SmbVersion,
                Some("Samba"),
            ),
            (
                fixture_udp_flow_key(161, 49_156),
                DpiPayloadContext {
                    ifindex: TAP_IFINDEX,
                    flow_key: fixture_udp_flow_key(161, 49_156),
                    source_endpoint: FLOW_ENDPOINT_A,
                    source_port: 161,
                    destination_port: 49_156,
                    transport_protocol: "udp",
                },
                b"3Com IntelliJack NJ220\n".as_slice(),
                RecogService::SnmpBanner,
                Some("3Com"),
            ),
            (
                fixture_udp_flow_key(5060, 49_157),
                DpiPayloadContext {
                    ifindex: TAP_IFINDEX,
                    flow_key: fixture_udp_flow_key(5060, 49_157),
                    source_endpoint: FLOW_ENDPOINT_A,
                    source_port: 5060,
                    destination_port: 49_157,
                    transport_protocol: "udp",
                },
                b"SIP/2.0 200 OK\r\nServer: Cisco-SIPGateway/IOS-15.2.4.M3\r\n\r\n".as_slice(),
                RecogService::SipBanner,
                Some("Cisco"),
            ),
        ];

        for (flow_key, context, payload, service, expected_vendor) in cases {
            accumulator.observe_dpi_payload_with_context(context, payload, 124);
            let snapshot = accumulator
                .snapshot(&(TAP_IFINDEX, flow_key, FLOW_ENDPOINT_A), 124)
                .0
                .expect("expected Recog match");
            assert_eq!(
                snapshot
                    .recog_matches
                    .iter()
                    .find(|matched| matched.service == service)
                    .and_then(|matched| matched.label.vendor.as_deref()),
                expected_vendor
            );
        }
    }

    #[test]
    fn accumulates_recog_dns_version_bind_match() {
        let flow_key = fixture_udp_flow_key(53, 49_158);
        let accumulator = FingerprintAccumulator::default();

        accumulator.observe_dpi_payload_with_context(
            DpiPayloadContext {
                ifindex: TAP_IFINDEX,
                flow_key,
                source_endpoint: FLOW_ENDPOINT_A,
                source_port: 53,
                destination_port: 49_158,
                transport_protocol: "udp",
            },
            &dns_version_bind_response("9.9.4-RedHat-9.9.4-38.el7_3.3"),
            124,
        );

        let snapshot = accumulator
            .snapshot(&(TAP_IFINDEX, flow_key, FLOW_ENDPOINT_A), 124)
            .0
            .expect("expected DNS Recog match");
        let matched = snapshot
            .recog_matches
            .iter()
            .find(|matched| matched.service == RecogService::DnsVersion)
            .expect("expected DNS version Recog match");

        assert_eq!(matched.label.product.as_deref(), Some("BIND"));
        assert_eq!(matched.label.version.as_deref(), Some("9.9.4"));
    }

    #[test]
    fn source_endpoint_a_resolves_to_endpoint_a_addr() {
        let bytes = tcp_syn_record_bytes(FLOW_ENDPOINT_A);
        let record = parse_tcp_syn_ring_record(&bytes).unwrap();
        assert_eq!(
            source_ip_from_flow_key(&record.flow_key, record.source_endpoint),
            Some(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 10)))
        );
    }

    // Builds a TcpSynSignatureRecord (eBPF #[repr(C)], 112 bytes, explicit
    // padding) whose raw SYN fields encode to LINUX_P0F_SIGNATURE. Offsets mirror
    // parse_tcp_syn_ring_record / the eBPF struct layout.
    fn tcp_syn_record_bytes(source_endpoint: u8) -> Vec<u8> {
        let mut bytes = vec![0u8; WIRE_TCP_SYN_RECORD_LEN];
        bytes[0..2].copy_from_slice(&WIRE_EVENT_VERSION.to_ne_bytes()); // version
        bytes[2..4].copy_from_slice(&4u16.to_ne_bytes()); // ip_version
        bytes[4] = 64; // ttl
        bytes[5] = 10; // window_scale
        bytes[6] = 5; // options_len
        bytes[7] = 0; // payload_class (empty)
        bytes[8] = source_endpoint;
        bytes[10..12].copy_from_slice(&29_200u16.to_ne_bytes()); // window_size
        bytes[12..14].copy_from_slice(&1_460u16.to_ne_bytes()); // mss
        bytes[16..20].copy_from_slice(&(QUIRK_DF | QUIRK_ID_PLUS).to_ne_bytes()); // quirks
        bytes[20..24].copy_from_slice(&TAP_IFINDEX.to_ne_bytes()); // ifindex
        bytes[24..32].copy_from_slice(&123u64.to_ne_bytes()); // observed_ns
        write_flow_key(&mut bytes[32..72], fixture_flow_key(443, 51_234));
        // options_layout: mss(2),sok(4),ts(8),nop(1),ws(3)
        bytes[72..77].copy_from_slice(&[2, 4, 8, 1, 3]);
        bytes[104..108].copy_from_slice(&FIRST_ISN.to_ne_bytes()); // isn
        bytes
    }

    fn fixture_flow_key(endpoint_a_port: u16, endpoint_b_port: u16) -> FlowKey {
        FlowKey {
            address_family: AF_INET,
            transport_protocol: 6,
            endpoint_a_port,
            endpoint_b_port,
            endpoint_a_addr: ipv4_addr([192, 0, 2, 10]),
            endpoint_b_addr: ipv4_addr([198, 51, 100, 20]),
        }
    }

    fn fixture_udp_flow_key(endpoint_a_port: u16, endpoint_b_port: u16) -> FlowKey {
        FlowKey {
            address_family: AF_INET,
            transport_protocol: 17,
            endpoint_a_port,
            endpoint_b_port,
            endpoint_a_addr: ipv4_addr([192, 0, 2, 10]),
            endpoint_b_addr: ipv4_addr([198, 51, 100, 20]),
        }
    }

    fn write_flow_key(bytes: &mut [u8], flow_key: FlowKey) {
        bytes[0..2].copy_from_slice(&flow_key.address_family.to_ne_bytes());
        bytes[2..4].copy_from_slice(&flow_key.transport_protocol.to_ne_bytes());
        bytes[4..6].copy_from_slice(&flow_key.endpoint_a_port.to_ne_bytes());
        bytes[6..8].copy_from_slice(&flow_key.endpoint_b_port.to_ne_bytes());
        bytes[8..24].copy_from_slice(&flow_key.endpoint_a_addr);
        bytes[24..40].copy_from_slice(&flow_key.endpoint_b_addr);
    }

    fn ipv4_addr(addr: [u8; 4]) -> [u8; 16] {
        let mut out = [0u8; 16];
        out[..4].copy_from_slice(&addr);
        out
    }

    const HTTP_SERVER_RESPONSE: &[u8] =
        b"HTTP/1.1 200 OK\r\nServer: Apache/2.4.58 (Ubuntu)\r\nContent-Length: 0\r\n\r\n";

    fn tls_client_hello_payload() -> Vec<u8> {
        let cipher_suites = [0x1301u16, 0x1302u16];
        let mut body = Vec::new();
        body.extend_from_slice(&[0x03, 0x03]);
        body.extend_from_slice(&[0u8; 32]);
        body.push(0x00);
        body.extend_from_slice(&((cipher_suites.len() * 2) as u16).to_be_bytes());
        for suite in cipher_suites {
            body.extend_from_slice(&suite.to_be_bytes());
        }
        body.push(0x01);
        body.push(0x00);
        body.extend_from_slice(&0u16.to_be_bytes());

        let body_len = body.len() as u32;
        let mut handshake = vec![
            0x01,
            ((body_len >> 16) & 0xff) as u8,
            ((body_len >> 8) & 0xff) as u8,
            (body_len & 0xff) as u8,
        ];
        handshake.extend_from_slice(&body);

        let record_len = handshake.len() as u16;
        let mut record = vec![0x16, 0x03, 0x03];
        record.extend_from_slice(&record_len.to_be_bytes());
        record.extend_from_slice(&handshake);
        record
    }

    fn ssh_kexinit_payload() -> Vec<u8> {
        let mut payload = vec![20];
        payload.extend_from_slice(&[7u8; 16]);
        push_name_list(&mut payload, "curve25519-sha256");
        push_name_list(&mut payload, "ssh-ed25519");
        push_name_list(&mut payload, "chacha20-poly1305@openssh.com");
        push_name_list(&mut payload, "aes128-ctr");
        push_name_list(&mut payload, "hmac-sha2-256");
        push_name_list(&mut payload, "hmac-sha1");
        push_name_list(&mut payload, "none");
        push_name_list(&mut payload, "zlib@openssh.com");
        push_name_list(&mut payload, "");
        push_name_list(&mut payload, "");
        payload.push(0);
        payload.extend_from_slice(&0u32.to_be_bytes());

        let block_size = 8usize;
        let mut padding_len = block_size - ((payload.len() + 5) % block_size);
        if padding_len < 4 {
            padding_len += block_size;
        }
        let packet_len = payload.len() + padding_len + 1;

        let mut packet = Vec::new();
        packet.extend_from_slice(&(packet_len as u32).to_be_bytes());
        packet.push(padding_len as u8);
        packet.extend_from_slice(&payload);
        packet.extend(std::iter::repeat_n(0, padding_len));
        packet
    }

    fn push_name_list(out: &mut Vec<u8>, value: &str) {
        out.extend_from_slice(&(value.len() as u32).to_be_bytes());
        out.extend_from_slice(value.as_bytes());
    }

    fn dns_version_bind_response(version: &str) -> Vec<u8> {
        let mut message = Vec::new();
        message.extend_from_slice(&0x1234u16.to_be_bytes());
        message.extend_from_slice(&0x8180u16.to_be_bytes());
        message.extend_from_slice(&1u16.to_be_bytes());
        message.extend_from_slice(&1u16.to_be_bytes());
        message.extend_from_slice(&0u16.to_be_bytes());
        message.extend_from_slice(&0u16.to_be_bytes());
        message.extend_from_slice(&[
            7, b'v', b'e', b'r', b's', b'i', b'o', b'n', 4, b'b', b'i', b'n', b'd', 0,
        ]);
        message.extend_from_slice(&16u16.to_be_bytes());
        message.extend_from_slice(&3u16.to_be_bytes());
        message.extend_from_slice(&[0xc0, 0x0c]);
        message.extend_from_slice(&16u16.to_be_bytes());
        message.extend_from_slice(&3u16.to_be_bytes());
        message.extend_from_slice(&0u32.to_be_bytes());
        let txt_len = version.len().min(255);
        let rdlen = txt_len + 1;
        message.extend_from_slice(&(rdlen as u16).to_be_bytes());
        message.push(txt_len as u8);
        message.extend_from_slice(&version.as_bytes()[..txt_len]);
        message
    }
}

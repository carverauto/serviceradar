use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::net::IpAddr;
use std::path::PathBuf;

use crate::host_slice::{
    host_slice_publication_allowed, host_slice_subject, validate_host_slice,
    validate_host_slice_allowlist,
};

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct Config {
    // NATS
    pub nats_url: String,
    #[serde(default)]
    pub nats_domain: Option<String>,
    #[serde(default)]
    pub nats_creds_file: Option<String>,
    pub stream_name: String,
    #[serde(default)]
    pub stream_subjects: Option<Vec<String>>,
    #[serde(default = "default_stream_max_bytes")]
    pub stream_max_bytes: i64,
    /// JetStream MaxAge for the dedicated flows stream (seconds).
    /// Default 6 hours — sized for recovery lag, not demo thrift.
    #[serde(default = "default_stream_max_age_secs")]
    pub stream_max_age_secs: u64,
    #[serde(default = "default_stream_replicas")]
    pub stream_replicas: usize,
    /// Durable path for in-progress subject rehome markers (survives pod restart).
    #[serde(default)]
    pub rehome_state_path: Option<PathBuf>,
    /// Explicit readiness marker path (must match the K8s readinessProbe path).
    #[serde(default)]
    pub ready_state_path: Option<PathBuf>,
    #[serde(default = "default_partition")]
    pub partition: String,

    // Buffering
    //
    // `channel_size` is the default per-listener bounded mpsc capacity. Each listener
    // owns its own channel so a noisy protocol cannot starve a quiet one. Individual
    // listeners may override this via `ListenerConfig::channel_size`.
    //
    // Backpressure note: tokio's `mpsc::try_send` rejects the *newest* message on
    // overflow (i.e. it is a `DropNewest` policy by construction). We do not expose
    // a `DropOldest` knob because the underlying channel cannot evict the head
    // without a custom ring buffer; pinning to `DropNewest` keeps behavior honest
    // and avoids a config field that silently no-ops. If/when we move to a ring
    // buffer or `broadcast`-style backpressure, reintroduce the policy here.
    #[serde(default = "default_channel_size")]
    pub channel_size: usize,
    #[serde(default = "default_batch_size")]
    pub batch_size: usize,
    #[serde(default = "default_publish_timeout_ms")]
    pub publish_timeout_ms: u64,

    // Security
    pub security: Option<SecurityConfig>,

    // Observability
    pub metrics_addr: Option<String>,

    // Per-host flow slices for netprobe attribution
    #[serde(default)]
    pub host_slices: Vec<HostSliceConfig>,
    #[serde(default)]
    pub host_slice_allowlist: Vec<String>,
    /// Retired shared template persistence. Any non-null value fails startup.
    #[serde(default)]
    pub template_store: Option<serde_json::Value>,

    // Listeners
    pub listeners: Vec<ListenerConfig>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct HostSliceConfig {
    pub agent_id: String,
    #[serde(default = "default_partition")]
    pub partition: String,
    #[serde(default)]
    pub host_ips: Vec<IpAddr>,
    #[serde(default)]
    pub host_network_visibility: HostNetworkVisibilityStatus,
}

impl HostSliceConfig {
    pub fn subject(&self) -> String {
        host_slice_subject(&self.agent_id)
    }

    pub fn host_network_visibility_enabled(&self) -> bool {
        self.host_network_visibility == HostNetworkVisibilityStatus::Enabled
    }
}

#[derive(Debug, Default, Serialize, Deserialize, Clone, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HostNetworkVisibilityStatus {
    Enabled,
    #[default]
    Unavailable,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
#[serde(tag = "protocol", rename_all = "lowercase")]
pub enum ListenerConfig {
    Sflow {
        listen_addr: String,
        subject: String,
        #[serde(default = "default_buffer_size")]
        buffer_size: usize,
        /// Optional override of the per-listener publisher channel capacity.
        /// Falls back to the top-level `Config::channel_size` when unset.
        #[serde(default)]
        channel_size: Option<usize>,
        #[serde(default)]
        max_samples_per_datagram: Option<u32>,
        /// Ceiling applied to the sampling rate each sample declares. sFlow
        /// carries it as a `u32`, so the wire value reaches 4,294,967,295 and
        /// downstream multiplies byte and packet counts by it. Unset uses
        /// `DEFAULT_MAX_SAMPLING_RATE` (1,000,000).
        #[serde(default)]
        max_sampling_rate: Option<u64>,
    },
    #[serde(rename = "ipfix_tls")]
    IpfixTls {
        #[serde(default = "default_ipfix_tls_addr")]
        listen_addr: String,
        subject: String,
        #[serde(default)]
        channel_size: Option<usize>,
        #[serde(flatten)]
        tls: IpfixTlsConfig,
    },
    Netflow {
        /// Explicit insecure compatibility mode; source addresses are not identities.
        #[serde(default)]
        allow_unauthenticated_templates: bool,
        listen_addr: String,
        subject: String,
        #[serde(default = "default_buffer_size")]
        buffer_size: usize,
        /// Optional override of the per-listener publisher channel capacity.
        /// Falls back to the top-level `Config::channel_size` when unset.
        #[serde(default)]
        channel_size: Option<usize>,
        #[serde(default = "default_max_templates")]
        max_templates: usize,
        #[serde(default = "default_max_template_fields")]
        max_template_fields: usize,
        #[serde(default)]
        pending_flows: Option<PendingFlowsCacheConfig>,
        /// Fallback sampling rate for exporters that do not report one.
        /// A value of 1 means unsampled/full-fidelity flows.
        #[serde(default)]
        default_sampling_rate: Option<u64>,
        /// Ceiling applied to any exporter-declared sampling rate before
        /// publication. Exporter sampling fields are unauthenticated wire input
        /// and decode to a full `u64`, so an absurd value would otherwise scale
        /// one flow into fabricated byte and packet volume downstream. Unset
        /// uses `DEFAULT_MAX_SAMPLING_RATE` (1,000,000), far above operational
        /// practice. Clamps are counted by `flow_collector_sampling_rate_clamped_total`.
        #[serde(default)]
        max_sampling_rate: Option<u64>,
        /// Per-exporter fallback sampling rates keyed by sampler IP address.
        /// These override `default_sampling_rate`.
        #[serde(default)]
        sampling_rate_overrides: HashMap<IpAddr, u64>,
        /// Maximum distinct exporters tracked by the parser for this listener.
        ///
        /// `netflow_parser` defaults to 10,000 and *evicts* past that (LRU),
        /// which silently degrades a fleet larger than the cap into constant
        /// eviction churn. Leaving this unset keeps the library default.
        /// Raising it costs memory proportional to the number of exporters.
        #[serde(default)]
        max_sources: Option<usize>,
    },
}

impl ListenerConfig {
    pub fn listen_addr(&self) -> &str {
        match self {
            ListenerConfig::Sflow { listen_addr, .. } => listen_addr,
            ListenerConfig::Netflow { listen_addr, .. }
            | ListenerConfig::IpfixTls { listen_addr, .. } => listen_addr,
        }
    }

    pub fn subject(&self) -> &str {
        match self {
            ListenerConfig::Sflow { subject, .. } => subject,
            ListenerConfig::Netflow { subject, .. } | ListenerConfig::IpfixTls { subject, .. } => {
                subject
            }
        }
    }

    pub fn buffer_size(&self) -> usize {
        match self {
            ListenerConfig::Sflow { buffer_size, .. } => *buffer_size,
            ListenerConfig::Netflow { buffer_size, .. } => *buffer_size,
            ListenerConfig::IpfixTls { tls, .. } => tls.max_message_size,
        }
    }

    /// Resolve the listener's bounded mpsc capacity. Falls back to the
    /// top-level default when the listener does not override.
    pub fn channel_size(&self, default: usize) -> usize {
        let override_value = match self {
            ListenerConfig::Sflow { channel_size, .. } => *channel_size,
            ListenerConfig::Netflow { channel_size, .. }
            | ListenerConfig::IpfixTls { channel_size, .. } => *channel_size,
        };
        override_value.unwrap_or(default)
    }

    pub fn protocol_name(&self) -> &'static str {
        match self {
            ListenerConfig::Sflow { .. } => "sflow",
            ListenerConfig::Netflow { .. } => "netflow",
            ListenerConfig::IpfixTls { .. } => "ipfix_tls",
        }
    }
}

fn default_ipfix_tls_addr() -> String {
    "0.0.0.0:4740".into()
}
fn default_tls_sessions() -> usize {
    64
}
fn default_exporter_sessions() -> usize {
    2
}
fn default_handshake_timeout() -> u64 {
    10
}
fn default_read_timeout() -> u64 {
    60
}
fn default_message_size() -> usize {
    65535
}
fn default_tls_sources() -> usize {
    128
}
fn default_sampling_rate() -> u64 {
    1
}

fn default_max_sampling_rate() -> u64 {
    crate::netflow::converter::DEFAULT_MAX_SAMPLING_RATE
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct IpfixTlsConfig {
    pub cert_file: PathBuf,
    pub key_file: PathBuf,
    pub client_ca_file: PathBuf,
    /// Lowercase SHA-256 leaf certificate fingerprints -> approved exporter ID.
    pub exporters: HashMap<String, String>,
    #[serde(default = "default_tls_sessions")]
    pub max_sessions: usize,
    #[serde(default = "default_exporter_sessions")]
    pub max_sessions_per_exporter: usize,
    #[serde(default = "default_handshake_timeout")]
    pub handshake_timeout_secs: u64,
    #[serde(default = "default_read_timeout")]
    pub read_timeout_secs: u64,
    #[serde(default = "default_message_size")]
    pub max_message_size: usize,
    #[serde(default = "default_tls_sources")]
    pub max_sources: usize,
    #[serde(default = "default_max_templates")]
    pub max_templates: usize,
    #[serde(default = "default_max_template_fields")]
    pub max_template_fields: usize,
    #[serde(default)]
    pub pending_flows: Option<PendingFlowsCacheConfig>,
    #[serde(default = "default_sampling_rate")]
    pub default_sampling_rate: u64,
    /// Ceiling applied to exporter-declared sampling rates. Authenticated
    /// exporters still declare their own values, so this stays defense in
    /// depth against a compromised or misconfigured one.
    #[serde(default = "default_max_sampling_rate")]
    pub max_sampling_rate: u64,
}

impl IpfixTlsConfig {
    pub fn validate(&self) -> anyhow::Result<()> {
        if self.cert_file.as_os_str().is_empty()
            || self.key_file.as_os_str().is_empty()
            || self.client_ca_file.as_os_str().is_empty()
        {
            anyhow::bail!("IPFIX TLS requires server cert/key and client CA paths");
        }
        if self.exporters.is_empty() || self.exporters.len() > 4096 {
            anyhow::bail!("IPFIX TLS exporters must contain 1..=4096 certificate identities");
        }
        for (fingerprint, identity) in &self.exporters {
            if fingerprint.len() != 64
                || !fingerprint
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            {
                anyhow::bail!(
                    "IPFIX TLS exporter fingerprints must be 64 lowercase SHA-256 hex digits"
                );
            }
            if identity.is_empty()
                || identity.len() > 64
                || !identity
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            {
                anyhow::bail!(
                    "IPFIX TLS exporter IDs must be 1..=64 ASCII letters, digits, dot, dash or underscore"
                );
            }
        }
        if !(1..=4096).contains(&self.max_sessions)
            || self.max_sessions_per_exporter == 0
            || self.max_sessions_per_exporter > self.max_sessions
        {
            anyhow::bail!(
                "IPFIX TLS session limits must be positive, per-exporter <= total <= 4096"
            );
        }
        if !(1..=600).contains(&self.handshake_timeout_secs)
            || !(1..=3600).contains(&self.read_timeout_secs)
        {
            anyhow::bail!("IPFIX TLS handshake/read deadlines must be 1..=600 / 1..=3600 seconds");
        }
        if !(16..=65535).contains(&self.max_message_size)
            || !(1..=10000).contains(&self.max_sources)
            || !(1..=10000).contains(&self.max_templates)
            || !(1..=100_000).contains(&self.max_template_fields)
            || self.default_sampling_rate == 0
            || self.max_sampling_rate == 0
            || self.max_sampling_rate > i64::MAX as u64
            || self.default_sampling_rate > self.max_sampling_rate
        {
            anyhow::bail!(
                "IPFIX TLS message, parser and sampling limits are outside supported bounds"
            );
        }
        Ok(())
    }
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct PendingFlowsCacheConfig {
    #[serde(default = "default_max_pending_flows")]
    pub max_pending_flows: usize,
    #[serde(default = "default_max_entries_per_template")]
    pub max_entries_per_template: usize,
    #[serde(default = "default_max_entry_size_bytes")]
    pub max_entry_size_bytes: usize,
    #[serde(default = "default_pending_ttl_secs")]
    pub ttl_secs: u64,
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum SecurityMode {
    Mtls,
    None,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct SecurityConfig {
    pub cert_policy_file: Option<String>,
    #[serde(default)]
    pub cert_policy_local_leaf_file: Option<String>,
    pub mode: SecurityMode,
    pub cert_dir: Option<String>,
    pub tls: Option<TlsConfig>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
pub struct TlsConfig {
    pub cert_file: Option<String>,
    pub key_file: Option<String>,
    pub ca_file: Option<String>,
}

impl SecurityConfig {
    pub fn cert_file_path(&self) -> Option<PathBuf> {
        self.build_path(self.tls.as_ref()?.cert_file.as_ref()?)
    }

    pub fn key_file_path(&self) -> Option<PathBuf> {
        self.build_path(self.tls.as_ref()?.key_file.as_ref()?)
    }

    pub fn ca_file_path(&self) -> Option<PathBuf> {
        self.build_path(self.tls.as_ref()?.ca_file.as_ref()?)
    }

    fn build_path(&self, file: &str) -> Option<PathBuf> {
        if let Some(cert_dir) = &self.cert_dir {
            Some(PathBuf::from(cert_dir).join(file))
        } else {
            Some(PathBuf::from(file))
        }
    }
}

fn default_buffer_size() -> usize {
    65536
}

fn default_channel_size() -> usize {
    10000
}

fn default_batch_size() -> usize {
    100
}

fn default_publish_timeout_ms() -> u64 {
    5000
}

fn default_partition() -> String {
    "default".to_string()
}

fn default_stream_max_bytes() -> i64 {
    // 10 GiB for the dedicated `flows` stream (order-of-magnitude above the
    // historical 1 GiB shared-events pin). Docker/tenant/helm overlays override
    // with capacity-safe values. Must NEVER reshape the shared `events` stream.
    10 * 1024 * 1024 * 1024
}

fn default_stream_max_age_secs() -> u64 {
    // 6 hours.
    6 * 60 * 60
}

fn default_stream_replicas() -> usize {
    1
}

fn default_max_templates() -> usize {
    2000
}

fn default_max_template_fields() -> usize {
    10_000
}

fn default_max_pending_flows() -> usize {
    256
}

fn default_max_entries_per_template() -> usize {
    1024
}

fn default_max_entry_size_bytes() -> usize {
    // Must match netflow_parser's PendingFlowCache limit (u16::MAX - 4).
    65531
}

fn default_pending_ttl_secs() -> u64 {
    300
}

/// Environment variable overriding a stream size or replica count:
/// `SERVICERADAR_JS_<STREAM>_<SUFFIX>`, where `<STREAM>` is the stream name
/// upper-cased with every non-alphanumeric character replaced by `_`. For the
/// `flows` stream: `SERVICERADAR_JS_FLOWS_MAX_BYTES` / `SERVICERADAR_JS_FLOWS_REPLICAS`.
pub(crate) fn stream_env_var(stream_name: &str, suffix: &str) -> String {
    let stream: String = stream_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_uppercase()
            } else {
                '_'
            }
        })
        .collect();
    format!("SERVICERADAR_JS_{stream}_{suffix}")
}

/// Parse an optional environment override that must be a positive integer.
/// An unset, empty or whitespace-only variable yields `None`; any other
/// non-positive-integer value is an error naming the variable, so startup fails
/// rather than running on a silently ignored size.
fn positive_env_override<T>(
    env: &impl Fn(&str) -> Option<OsString>,
    name: &str,
) -> anyhow::Result<Option<T>>
where
    T: std::str::FromStr + PartialOrd + Default,
{
    let Some(raw) = env(name) else {
        return Ok(None);
    };
    let Some(text) = raw.to_str() else {
        anyhow::bail!("{name} must be a positive integer, got a non-UTF-8 value");
    };
    let text = text.trim();
    if text.is_empty() {
        return Ok(None);
    }
    match text.parse::<T>() {
        Ok(value) if value > T::default() => Ok(Some(value)),
        _ => anyhow::bail!("{name} must be a positive integer, got {text:?}"),
    }
}

impl Config {
    pub fn from_file(path: &str) -> anyhow::Result<Self> {
        let content = std::fs::read_to_string(path)?;
        Self::from_json_with_env(&content, |name| std::env::var_os(name))
    }

    /// Parse the JSON config, apply environment size overrides, then validate.
    /// Precedence for the stream size and replicas: environment, then JSON,
    /// then the compiled default.
    pub(crate) fn from_json_with_env(
        content: &str,
        env: impl Fn(&str) -> Option<OsString>,
    ) -> anyhow::Result<Self> {
        let mut config: Config = serde_json::from_str(content)?;
        config.apply_env_overrides(&env)?;
        config.validate()?;
        Ok(config)
    }

    fn apply_env_overrides(
        &mut self,
        env: &impl Fn(&str) -> Option<OsString>,
    ) -> anyhow::Result<()> {
        if self.stream_name == "events" {
            // Legacy mode never sizes the shared `events` stream (the otel
            // log-collector owns it), so its SERVICERADAR_JS_EVENTS_* keys are
            // not ours to read.
            return Ok(());
        }
        let max_bytes_var = stream_env_var(&self.stream_name, "MAX_BYTES");
        if let Some(max_bytes) = positive_env_override::<i64>(env, &max_bytes_var)? {
            log::info!(
                "{max_bytes_var}={max_bytes} overrides stream_max_bytes={}",
                self.stream_max_bytes
            );
            self.stream_max_bytes = max_bytes;
        }
        let replicas_var = stream_env_var(&self.stream_name, "REPLICAS");
        if let Some(replicas) = positive_env_override::<usize>(env, &replicas_var)? {
            log::info!(
                "{replicas_var}={replicas} overrides stream_replicas={}",
                self.stream_replicas
            );
            self.stream_replicas = replicas;
        }
        Ok(())
    }

    pub fn validate(&self) -> anyhow::Result<()> {
        if self.nats_url.is_empty() {
            anyhow::bail!("nats_url cannot be empty");
        }
        if self.stream_name.is_empty() {
            anyhow::bail!("stream_name cannot be empty");
        }
        if self.stream_replicas == 0 {
            anyhow::bail!("stream_replicas must be > 0");
        }
        if self.stream_max_age_secs == 0 {
            anyhow::bail!("stream_max_age_secs must be > 0");
        }
        if self.stream_max_bytes <= 0 {
            anyhow::bail!("stream_max_bytes must be > 0");
        }
        if self.channel_size == 0 {
            anyhow::bail!("channel_size must be > 0");
        }
        if self.listeners.is_empty() {
            anyhow::bail!("at least one listener is required");
        }
        if self.template_store.is_some() {
            anyhow::bail!(
                "shared template_store is unsupported: remove it and use authenticated IPFIX TLS; insecure UDP templates are listener-local only"
            );
        }

        // Check for duplicate listen addresses
        let mut seen_addrs = HashSet::new();
        for (i, listener) in self.listeners.iter().enumerate() {
            let addr = listener.listen_addr();
            if addr.is_empty() {
                anyhow::bail!("listener[{}]: listen_addr cannot be empty", i);
            }
            if listener.subject().is_empty() {
                anyhow::bail!("listener[{}]: subject cannot be empty", i);
            }
            // NATS publish subjects must be concrete (no whole-token * / >).
            if !crate::publisher::is_valid_listener_publish_subject(listener.subject()) {
                anyhow::bail!(
                    "listener[{}]: subject {:?} must be a concrete NATS subject (no whole-token * or >)",
                    i,
                    listener.subject()
                );
            }
            if !seen_addrs.insert(addr.to_string()) {
                anyhow::bail!("listener[{}]: duplicate listen_addr '{}'", i, addr);
            }
            if listener.channel_size(self.channel_size) == 0 {
                anyhow::bail!("listener[{}]: channel_size must be > 0", i);
            }

            if let ListenerConfig::IpfixTls { tls, .. } = listener {
                tls.validate()?;
            }

            // Validate netflow-specific pending_flows config
            if let ListenerConfig::Netflow {
                pending_flows: Some(pf),
                ..
            }
            | ListenerConfig::IpfixTls {
                tls:
                    IpfixTlsConfig {
                        pending_flows: Some(pf),
                        ..
                    },
                ..
            } = listener
            {
                if pf.max_pending_flows == 0 || pf.max_pending_flows > 10_000 {
                    anyhow::bail!(
                        "listener[{}]: pending_flows.max_pending_flows must be 1..=10,000",
                        i
                    );
                }
                if pf.max_entries_per_template == 0 || pf.max_entries_per_template > 100_000 {
                    anyhow::bail!(
                        "listener[{}]: pending_flows.max_entries_per_template must be 1..=100,000",
                        i
                    );
                }
                if pf.max_entry_size_bytes == 0 || pf.max_entry_size_bytes > 65_531 {
                    anyhow::bail!(
                        "listener[{}]: pending_flows.max_entry_size_bytes must be 1..=65,531",
                        i
                    );
                }
                if pf.ttl_secs == 0 || pf.ttl_secs > 3600 {
                    anyhow::bail!("listener[{}]: pending_flows.ttl_secs must be 1..=3,600", i);
                }
            }

            if let ListenerConfig::Sflow {
                max_sampling_rate, ..
            } = listener
                && let Some(ceiling) = max_sampling_rate
                && (*ceiling == 0 || *ceiling > i64::MAX as u64)
            {
                anyhow::bail!(
                    "listener[{}]: max_sampling_rate must be 1..={}",
                    i,
                    i64::MAX
                );
            }

            if let ListenerConfig::Netflow {
                default_sampling_rate,
                max_sampling_rate,
                sampling_rate_overrides,
                max_templates,
                max_template_fields,
                ..
            } = listener
            {
                if *max_templates == 0 || *max_templates > 10_000 {
                    anyhow::bail!("listener[{}]: max_templates must be 1..=10,000", i);
                }
                if *max_template_fields == 0 || *max_template_fields > 100_000 {
                    anyhow::bail!("listener[{}]: max_template_fields must be 1..=100,000", i);
                }
                if matches!(default_sampling_rate, Some(0)) {
                    anyhow::bail!("listener[{}]: default_sampling_rate must be > 0", i);
                }
                // The published column is signed (`bigint` / Go `int64`), so a
                // ceiling above i64::MAX could not round-trip even if it were
                // meaningful. Without an upper bound the guard is advisory: an
                // operator raising it to u64::MAX restores the unbounded
                // behavior this ceiling exists to prevent.
                if let Some(ceiling) = max_sampling_rate
                    && (*ceiling == 0 || *ceiling > i64::MAX as u64)
                {
                    anyhow::bail!(
                        "listener[{}]: max_sampling_rate must be 1..={}",
                        i,
                        i64::MAX
                    );
                }
                // A ceiling below a configured fallback would clamp every
                // record that falls back, which is certainly a misconfiguration.
                let ceiling = max_sampling_rate.unwrap_or(default_max_sampling_rate());
                if let Some(fallback) = default_sampling_rate
                    && *fallback > ceiling
                {
                    anyhow::bail!(
                        "listener[{}]: default_sampling_rate ({}) exceeds max_sampling_rate ({})",
                        i,
                        fallback,
                        ceiling
                    );
                }

                for (exporter, rate) in sampling_rate_overrides {
                    if *rate == 0 {
                        anyhow::bail!(
                            "listener[{}]: sampling_rate_overrides[{}] must be > 0",
                            i,
                            exporter
                        );
                    }
                    if *rate > ceiling {
                        anyhow::bail!(
                            "listener[{}]: sampling_rate_overrides[{}] ({}) exceeds max_sampling_rate ({})",
                            i,
                            exporter,
                            rate,
                            ceiling
                        );
                    }
                }
            }
        }
        for (i, slice) in self.host_slices.iter().enumerate() {
            validate_host_slice(slice, i)?;
        }
        validate_host_slice_allowlist(&self.host_slice_allowlist)?;

        // stream_subjects: reject filters that overlap the raw-flow namespace via
        // NATS pattern coverage (not just a flows.raw. textual prefix). This is
        // the source of truth; Helm is an early UX check only.
        if let Some(subjects) = &self.stream_subjects {
            for (i, subject) in subjects.iter().enumerate() {
                if subject.is_empty() {
                    anyhow::bail!("stream_subjects[{i}]: subject cannot be empty");
                }
                if !crate::publisher::is_protocol_valid_nats_subject(subject) {
                    anyhow::bail!(
                        "stream_subjects[{i}]: {subject:?} is not a protocol-valid NATS subject \
                         (no whitespace/empty tokens; a whole-token '>' wildcard must be terminal)"
                    );
                }
                if crate::publisher::pattern_overlaps_flow_namespace(subject) {
                    anyhow::bail!(
                        "stream_subjects[{i}]: {subject:?} uses a NATS filter that intersects \
                         flows.raw.> or flow.host-slice.>; use concrete leaves (EventWriter \
                         requires exact subjects; wildcards block rehome and leave extensions unconsumed)"
                    );
                }
            }
        }

        Ok(())
    }

    pub fn stream_subjects_resolved(&self) -> Vec<String> {
        let mut subjects: Vec<String> = self.stream_subjects.clone().unwrap_or_default();

        // Add each listener's subject
        for listener in &self.listeners {
            let subj = listener.subject().to_string();
            if !subjects.contains(&subj) {
                subjects.push(subj);
            }
        }
        for slice in self
            .host_slices
            .iter()
            .filter(|slice| host_slice_publication_allowed(self, slice))
        {
            let subject = slice.subject();
            if !subjects.contains(&subject) {
                subjects.push(subject);
            }
        }

        subjects.sort();
        subjects.dedup();
        subjects
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_valid_multi_listener_config() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "nats_domain": "synthetic_edge",
            "stream_name": "flows",
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                },
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        assert!(config.validate().is_ok());
        assert_eq!(config.nats_domain.as_deref(), Some("synthetic_edge"));
        assert_eq!(config.listeners.len(), 2);
        assert_eq!(config.channel_size, 10000);
        assert_eq!(config.batch_size, 100);
        assert_eq!(config.stream_max_age_secs, 6 * 60 * 60);
        assert_eq!(config.stream_max_bytes, 10 * 1024 * 1024 * 1024);
    }

    #[test]
    fn test_rehomeable_flow_subject_is_prefix_safe() {
        use crate::publisher::is_rehomeable_flow_subject;

        let required = vec![
            "flows.raw.netflow".to_string(),
            "flow.host-slice.agent-1".to_string(),
        ];
        assert!(is_rehomeable_flow_subject("flows.raw.netflow", &required));
        assert!(is_rehomeable_flow_subject("flows.raw.sflow", &required));
        assert!(is_rehomeable_flow_subject(
            "flow.host-slice.agent-1",
            &required
        ));
        // Not configured host-slice — leave on events.
        assert!(!is_rehomeable_flow_subject(
            "flow.host-slice.other",
            &required
        ));
        // Unrelated events subjects must never rehome.
        assert!(!is_rehomeable_flow_subject("logs.syslog", &required));
        assert!(!is_rehomeable_flow_subject("k8s.inventory", &required));
        assert!(!is_rehomeable_flow_subject("events.>", &required));
    }

    #[test]
    fn test_stream_max_age_secs_override() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "flows",
            "stream_max_age_secs": 7200,
            "stream_max_bytes": 10737418240,
            "listeners": [
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        assert!(config.validate().is_ok());
        assert_eq!(config.stream_max_age_secs, 7200);
        assert_eq!(config.stream_max_bytes, 10737418240);
    }

    #[test]
    fn test_empty_listeners_fails() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": []
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let err = config.validate().unwrap_err();
        assert!(err.to_string().contains("at least one listener"));
    }

    #[test]
    fn test_missing_nats_url_fails() {
        let json = r#"{
            "nats_url": "",
            "stream_name": "events",
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        assert!(config.validate().is_err());
    }

    #[test]
    fn test_duplicate_listen_addr_fails() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                },
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.netflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let err = config.validate().unwrap_err();
        assert!(err.to_string().contains("duplicate listen_addr"));
    }

    #[test]
    fn pending_entry_size_bounds_match_parser_limit() {
        // The locked netflow_parser accepts pending entries of 1..=65531
        // (u16::MAX - 4, reserving the FlowSet header) and panics the
        // handler build otherwise; startup validation must enforce the same
        // bound so a default or configured value can never panic at runtime.
        let defaults: PendingFlowsCacheConfig =
            serde_json::from_value(serde_json::json!({})).unwrap();
        assert_eq!(defaults.max_entry_size_bytes, 65_531);
        fn config_with_entry_size(size: serde_json::Value) -> Config {
            serde_json::from_value(serde_json::json!({
                "nats_url": "nats://localhost:4222",
                "stream_name": "flows",
                "listeners": [{
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow",
                    "pending_flows": { "max_entry_size_bytes": size }
                }]
            }))
            .unwrap()
        }
        for size in [1, 65_531] {
            config_with_entry_size(serde_json::json!(size))
                .validate()
                .unwrap();
        }
        for size in [0, 65_532, 65_535, 1_048_576] {
            let err = config_with_entry_size(serde_json::json!(size))
                .validate()
                .unwrap_err()
                .to_string();
            assert!(
                err.contains("max_entry_size_bytes"),
                "size={size} err={err}"
            );
        }
    }

    #[test]
    fn test_pending_flows_validation() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": [
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow",
                    "pending_flows": {
                        "max_pending_flows": 0
                    }
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let err = config.validate().unwrap_err();
        assert!(err.to_string().contains("max_pending_flows"));
    }

    #[test]
    fn test_stream_subjects_resolved_merges_listeners() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "stream_subjects": ["flows.raw.extra"],
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                },
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let subjects = config.stream_subjects_resolved();
        assert!(subjects.contains(&"flows.raw.sflow".to_string()));
        assert!(subjects.contains(&"flows.raw.netflow".to_string()));
        assert!(subjects.contains(&"flows.raw.extra".to_string()));
    }

    #[test]
    fn validate_rejects_listener_wildcard_publish_subject() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "flows",
            "listeners": [
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.>"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let err = config.validate().unwrap_err().to_string();
        assert!(err.contains("concrete"), "{err}");
    }

    #[test]
    fn validate_rejects_stream_subject_namespace_wildcards() {
        for subject in ["*.>", "flows.>", "*.raw.>", "flows.raw.>"] {
            let json = format!(
                r#"{{
                "nats_url": "nats://localhost:4222",
                "stream_name": "flows",
                "stream_subjects": ["{subject}"],
                "listeners": [{{
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }}]
            }}"#
            );
            let config: Config = serde_json::from_str(&json).unwrap();
            let err = config.validate().unwrap_err().to_string();
            assert!(
                err.contains("covers") || err.contains("wildcard") || err.contains("flows.raw"),
                "subject={subject} err={err}"
            );
        }
    }

    #[test]
    fn validate_rejects_nonterminal_tail_wildcards() {
        for subject in ["logs.>.vendor", "logs.>.>"] {
            let json = format!(
                r#"{{
                "nats_url": "nats://localhost:4222",
                "stream_name": "flows",
                "stream_subjects": ["{subject}"],
                "listeners": [{{
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }}]
            }}"#
            );
            let config: Config = serde_json::from_str(&json).unwrap();
            let err = config.validate().unwrap_err().to_string();
            assert!(
                err.contains("protocol-valid"),
                "subject={subject} err={err}"
            );
        }
    }

    #[test]
    fn validate_preserves_embedded_literal_wildcard_characters() {
        for subject in ["logs.vend*or", "logs.vendor>.tail"] {
            let json = format!(
                r#"{{
                "nats_url": "nats://localhost:4222",
                "stream_name": "flows",
                "stream_subjects": ["{subject}"],
                "listeners": [{{
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }}]
            }}"#
            );
            let config: Config = serde_json::from_str(&json).unwrap();
            config.validate().unwrap();
        }
    }

    #[test]
    fn test_stream_subjects_requires_host_slice_allowlist() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "host_slice_allowlist": ["agent-1"],
            "host_slices": [
                {
                    "agent_id": "agent-1",
                    "host_ips": ["192.0.2.10"],
                    "host_network_visibility": "enabled"
                },
                {
                    "agent_id": "agent-2",
                    "host_ips": ["192.0.2.20"],
                    "host_network_visibility": "enabled"
                }
            ],
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        config.validate().unwrap();

        let subjects = config.stream_subjects_resolved();

        assert!(subjects.contains(&"flow.host-slice.agent-1".to_string()));
        assert!(!subjects.contains(&"flow.host-slice.agent-2".to_string()));
    }

    #[test]
    fn test_host_slice_allowlist_validation() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "host_slice_allowlist": ["agent.1"],
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();

        assert!(
            config
                .validate()
                .unwrap_err()
                .to_string()
                .contains("host_slice_allowlist")
        );
    }

    #[test]
    fn test_sflow_specific_options() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow",
                    "max_samples_per_datagram": 1000
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        assert!(config.validate().is_ok());
        match &config.listeners[0] {
            ListenerConfig::Sflow {
                max_samples_per_datagram,
                ..
            } => {
                assert_eq!(*max_samples_per_datagram, Some(1000));
            }
            _ => panic!("Expected Sflow variant"),
        }
    }

    #[test]
    fn test_security_config_path_resolution() {
        let config = SecurityConfig {
            cert_policy_file: None,
            cert_policy_local_leaf_file: None,
            mode: SecurityMode::Mtls,
            cert_dir: Some("/etc/serviceradar/certs".to_string()),
            tls: Some(TlsConfig {
                cert_file: Some("flow-client.crt".to_string()),
                key_file: Some("flow-client.key".to_string()),
                ca_file: Some("ca.crt".to_string()),
            }),
        };

        assert_eq!(
            config.cert_file_path(),
            Some(PathBuf::from("/etc/serviceradar/certs/flow-client.crt"))
        );
        assert_eq!(
            config.key_file_path(),
            Some(PathBuf::from("/etc/serviceradar/certs/flow-client.key"))
        );
        assert_eq!(
            config.ca_file_path(),
            Some(PathBuf::from("/etc/serviceradar/certs/ca.crt"))
        );
    }

    #[test]
    fn test_per_listener_channel_size_override() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "channel_size": 5000,
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow",
                    "channel_size": 1234
                },
                {
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        config.validate().unwrap();
        assert_eq!(config.channel_size, 5000);
        assert_eq!(config.listeners[0].channel_size(config.channel_size), 1234);
        assert_eq!(config.listeners[1].channel_size(config.channel_size), 5000);
    }

    #[test]
    fn test_zero_channel_size_fails() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "channel_size": 0,
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let err = config.validate().unwrap_err();
        assert!(err.to_string().contains("channel_size"));
    }

    #[test]
    fn test_zero_listener_channel_size_fails() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow",
                    "channel_size": 0
                }
            ]
        }"#;
        let config: Config = serde_json::from_str(json).unwrap();
        let err = config.validate().unwrap_err();
        assert!(err.to_string().contains("channel_size"));
    }

    #[test]
    fn test_normalize_stream_subjects_drops_covered_exacts() {
        use crate::publisher::{normalize_stream_subjects, subject_covers};

        assert!(subject_covers("flows.raw.>", "flows.raw.netflow"));
        assert!(subject_covers("flows.raw.>", "flows.raw.sflow"));
        assert!(subject_covers("flows.raw.>", "flows.raw.ipfix.v9"));
        assert!(!subject_covers("flows.raw.netflow", "flows.raw.sflow"));
        assert!(!subject_covers("flows.raw.*", "flows.raw.ipfix.v9"));
        assert!(subject_covers("flows.raw.*", "flows.raw.ipfix"));

        // Wildcard vs wildcard: * must NOT cover >; > covers *.
        assert!(!subject_covers("flows.raw.*", "flows.raw.>"));
        assert!(subject_covers("flows.raw.>", "flows.raw.*"));
        assert!(!subject_covers("flows.*.netflow", "flows.raw.sflow"));
        assert!(subject_covers("flows.*.netflow", "flows.raw.netflow"));
        assert!(!subject_covers(
            "flows.*.netflow",
            "flows.raw.other.netflow"
        ));

        let normalized = normalize_stream_subjects(vec![
            "flows.raw.>".to_string(),
            "flows.raw.netflow".to_string(),
            "flows.raw.sflow".to_string(),
        ]);
        assert_eq!(normalized, vec!["flows.raw.>".to_string()]);

        let star_and_gt = normalize_stream_subjects(vec![
            "flows.raw.>".to_string(),
            "flows.raw.*".to_string(),
            "flows.raw.netflow".to_string(),
        ]);
        assert_eq!(star_and_gt, vec!["flows.raw.>".to_string()]);

        let star = normalize_stream_subjects(vec![
            "flows.raw.*".to_string(),
            "flows.raw.netflow".to_string(),
            "flows.raw.sflow".to_string(),
        ]);
        assert_eq!(star, vec!["flows.raw.*".to_string()]);

        let mixed = normalize_stream_subjects(vec![
            "flows.raw.netflow".to_string(),
            "flows.raw.sflow".to_string(),
            "events.device".to_string(),
        ]);
        assert_eq!(
            mixed,
            vec![
                "events.device".to_string(),
                "flows.raw.netflow".to_string(),
                "flows.raw.sflow".to_string(),
            ]
        );
    }

    #[test]
    fn image_baked_config_targets_flows_with_capacity_safe_cap() {
        let raw = include_str!("../flow-collector.json");
        let config: Config = serde_json::from_str(raw).expect("flow-collector.json parses");
        assert_eq!(config.stream_name, "flows");
        // Image/docker bake uses a capacity-safe override, not the 10 GiB binary default.
        assert_eq!(config.stream_max_bytes, 1024 * 1024 * 1024);
        assert!(config.stream_max_age_secs > 0);
    }

    #[test]
    fn omitted_retention_fields_default_but_events_name_is_legacy() {
        let raw = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": [{"protocol":"netflow","listen_addr":"0.0.0.0:2055","subject":"flows.raw.netflow"}]
        }"#;
        let config: Config = serde_json::from_str(raw).unwrap();
        assert_eq!(config.stream_name, "events");
        // Defaults apply for parsing; publisher must not reshape events with them.
        assert_eq!(config.stream_max_bytes, 10 * 1024 * 1024 * 1024);
    }

    #[test]
    fn authenticated_listener_requires_explicit_identities_and_bounded_configuration() {
        let mut value: serde_json::Value =
            serde_json::from_str(include_str!("../flow-collector.json")).unwrap();
        value["listeners"] = serde_json::json!([{
            "protocol": "ipfix_tls", "subject": "flows.raw.ipfix", "cert_file": "server.pem",
            "key_file": "server-key.pem", "client_ca_file": "client-ca.pem", "exporters": { "a".repeat(64): "exporter-a" }
        }]);
        let control = Config::from_json_with_env(&value.to_string(), |_| None).unwrap();
        assert_eq!(control.listeners[0].listen_addr(), "0.0.0.0:4740");
        for (key, invalid) in [
            ("exporters", serde_json::json!({})),
            ("exporters", serde_json::json!({"invalid": "exporter-a"})),
            ("exporters", serde_json::json!({"a".repeat(64): ""})),
            ("cert_file", serde_json::json!("")),
            ("client_ca_file", serde_json::json!("")),
            ("max_sessions", serde_json::json!(0)),
            ("max_sessions_per_exporter", serde_json::json!(65)),
            ("handshake_timeout_secs", serde_json::json!(0)),
            ("read_timeout_secs", serde_json::json!(3601)),
            ("max_message_size", serde_json::json!(65536)),
            ("max_sources", serde_json::json!(0)),
            ("max_templates", serde_json::json!(0)),
            ("max_templates", serde_json::json!(10001)),
            ("max_template_fields", serde_json::json!(0)),
            ("max_template_fields", serde_json::json!(100_001)),
            ("default_sampling_rate", serde_json::json!(0)),
            ("max_sampling_rate", serde_json::json!(0)),
            ("pending_flows", serde_json::json!({"max_pending_flows": 0})),
        ] {
            let mut changed = value.clone();
            changed["listeners"][0][key] = invalid;
            assert!(
                Config::from_json_with_env(&changed.to_string(), |_| None).is_err(),
                "accepted invalid TLS {key}"
            );
        }
    }

    #[test]
    fn legacy_shared_store_fails_closed_at_config_load() {
        let mut value: serde_json::Value =
            serde_json::from_str(include_str!("../flow-collector.json")).unwrap();
        value["template_store"] = serde_json::json!({"kv_bucket": "test_templates"});
        let error = Config::from_json_with_env(&value.to_string(), |_| None).unwrap_err();
        assert!(
            error
                .to_string()
                .contains("shared template_store is unsupported")
        );
    }

    #[test]
    fn template_store_omitted_means_disabled() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "events",
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "0.0.0.0:6343",
                    "subject": "flows.raw.sflow"
                }
            ]
        }"#;
        let cfg: Config = serde_json::from_str(json).expect("deserialize");
        assert!(cfg.template_store.is_none());
    }

    #[test]
    fn netflow_listener_accepts_max_sources() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "flows",
            "listeners": [{
                "protocol": "netflow",
                "listen_addr": "0.0.0.0:2055",
                "subject": "flows.raw.netflow",
                "max_sources": 25000
            }]
        }"#;
        let cfg: Config = serde_json::from_str(json).expect("config should parse");
        match &cfg.listeners[0] {
            ListenerConfig::Netflow { max_sources, .. } => {
                assert_eq!(*max_sources, Some(25_000));
            }
            other => panic!("expected netflow listener, got {other:?}"),
        }
    }

    #[test]
    fn netflow_listener_bounds_the_sampling_rate_ceiling() {
        let base = serde_json::json!({
            "nats_url": "nats://localhost:4222",
            "stream_name": "flows",
            "listeners": [{
                "protocol": "netflow",
                "listen_addr": "0.0.0.0:2055",
                "subject": "flows.raw.netflow"
            }]
        });

        // Unset means the default ceiling, not unbounded.
        let cfg: Config = serde_json::from_str(&base.to_string()).expect("config should parse");
        match &cfg.listeners[0] {
            ListenerConfig::Netflow {
                max_sampling_rate, ..
            } => assert_eq!(*max_sampling_rate, None),
            other => panic!("expected netflow listener, got {other:?}"),
        }

        // A zero ceiling would clamp every rate to 1 and erase all volume. A
        // ceiling below a configured fallback would clamp every fallback
        // record. Both are rejected rather than silently applied.
        for invalid in [
            serde_json::json!({"max_sampling_rate": 0}),
            serde_json::json!({"max_sampling_rate": 10, "default_sampling_rate": 100}),
            serde_json::json!({
                "max_sampling_rate": 10,
                "sampling_rate_overrides": {"192.0.2.1": 100}
            }),
            // Above i64::MAX the published column (bigint / Go int64) cannot
            // represent the value, and an unbounded knob would let an operator
            // restore the behavior the ceiling exists to prevent.
            serde_json::json!({"max_sampling_rate": u64::MAX}),
            serde_json::json!({"max_sampling_rate": i64::MAX as u64 + 1}),
        ] {
            let mut changed = base.clone();
            for (key, v) in invalid.as_object().expect("object") {
                changed["listeners"][0][key] = v.clone();
            }
            let cfg: Config =
                serde_json::from_str(&changed.to_string()).expect("config should parse");
            assert!(
                cfg.validate().is_err(),
                "accepted invalid sampling bound: {invalid}"
            );
        }

        // A plausible ceiling above the fallback is accepted.
        let mut ok = base.clone();
        ok["listeners"][0]["max_sampling_rate"] = serde_json::json!(50_000);
        ok["listeners"][0]["default_sampling_rate"] = serde_json::json!(1_000);
        let cfg: Config = serde_json::from_str(&ok.to_string()).expect("config should parse");
        cfg.validate().expect("plausible sampling bounds are valid");
        match &cfg.listeners[0] {
            ListenerConfig::Netflow {
                max_sampling_rate, ..
            } => assert_eq!(*max_sampling_rate, Some(50_000)),
            other => panic!("expected netflow listener, got {other:?}"),
        }

        // The boundary itself is representable downstream, so it is allowed.
        let mut edge = base.clone();
        edge["listeners"][0]["max_sampling_rate"] = serde_json::json!(i64::MAX as u64);
        let cfg: Config = serde_json::from_str(&edge.to_string()).expect("config should parse");
        cfg.validate().expect("i64::MAX is representable");
    }

    /// An sFlow listener shares the ceiling: its samples declare a `u32` rate,
    /// and a netflow listener routes sFlow datagrams through its own fallback.
    #[test]
    fn sflow_listener_bounds_the_sampling_rate_ceiling() {
        let base = serde_json::json!({
            "nats_url": "nats://localhost:4222",
            "stream_name": "flows",
            "listeners": [{
                "protocol": "sflow",
                "listen_addr": "0.0.0.0:6343",
                "subject": "flows.raw.sflow"
            }]
        });

        let cfg: Config = serde_json::from_str(&base.to_string()).expect("config should parse");
        match &cfg.listeners[0] {
            ListenerConfig::Sflow {
                max_sampling_rate, ..
            } => assert_eq!(*max_sampling_rate, None),
            other => panic!("expected sflow listener, got {other:?}"),
        }

        for invalid in [0u64, i64::MAX as u64 + 1, u64::MAX] {
            let mut changed = base.clone();
            changed["listeners"][0]["max_sampling_rate"] = serde_json::json!(invalid);
            let cfg: Config =
                serde_json::from_str(&changed.to_string()).expect("config should parse");
            assert!(
                cfg.validate().is_err(),
                "accepted invalid sflow ceiling: {invalid}"
            );
        }

        let mut ok = base.clone();
        ok["listeners"][0]["max_sampling_rate"] = serde_json::json!(2_000);
        let cfg: Config = serde_json::from_str(&ok.to_string()).expect("config should parse");
        cfg.validate().expect("a plausible sflow ceiling is valid");
    }

    #[test]
    fn netflow_max_sources_defaults_to_none() {
        let json = r#"{
            "nats_url": "nats://localhost:4222",
            "stream_name": "flows",
            "listeners": [{
                "protocol": "netflow",
                "listen_addr": "0.0.0.0:2055",
                "subject": "flows.raw.netflow"
            }]
        }"#;
        let cfg: Config = serde_json::from_str(json).expect("config should parse");
        match &cfg.listeners[0] {
            // None means "leave the library default of 10_000 alone".
            ListenerConfig::Netflow { max_sources, .. } => assert_eq!(*max_sources, None),
            other => panic!("expected netflow listener, got {other:?}"),
        }
    }

    #[test]
    fn netflow_template_limits_validation() {
        let base_json = |extra: &str| {
            format!(
                r#"{{
                "nats_url": "nats://localhost:4222",
                "stream_name": "flows",
                "listeners": [{{
                    "protocol": "netflow",
                    "listen_addr": "0.0.0.0:2055",
                    "subject": "flows.raw.netflow"
                    {extra}
                }}]
            }}"#
            )
        };

        // Defaults are valid
        let cfg: Config = serde_json::from_str(&base_json("")).unwrap();
        assert!(cfg.validate().is_ok());

        // Valid boundaries
        for extra in [
            r#", "max_templates": 1"#,
            r#", "max_templates": 10000"#,
            r#", "max_template_fields": 1"#,
            r#", "max_template_fields": 100000"#,
        ] {
            let cfg: Config = serde_json::from_str(&base_json(extra)).unwrap();
            assert!(cfg.validate().is_ok(), "extra={extra} should be valid");
        }

        // Invalid boundaries
        for (extra, field) in [
            (r#", "max_templates": 0"#, "max_templates"),
            (r#", "max_templates": 10001"#, "max_templates"),
            (r#", "max_template_fields": 0"#, "max_template_fields"),
            (r#", "max_template_fields": 100001"#, "max_template_fields"),
        ] {
            let cfg: Config = serde_json::from_str(&base_json(extra)).unwrap();
            let err = cfg.validate().unwrap_err().to_string();
            assert!(
                err.contains(field),
                "extra={extra} expected error containing {field}, got: {err}"
            );
        }
    }

    const GIB: i64 = 1024 * 1024 * 1024;

    /// flows config whose JSON sets the stream size and replicas.
    const FLOWS_JSON_WITH_SIZE: &str = r#"{
        "nats_url": "nats://localhost:4222",
        "stream_name": "flows",
        "stream_max_bytes": 1073741824,
        "stream_replicas": 1,
        "listeners": [{"protocol":"netflow","listen_addr":"0.0.0.0:2055","subject":"flows.raw.netflow"}]
    }"#;

    /// flows config that leaves size and replicas to the compiled defaults.
    const FLOWS_JSON_NO_SIZE: &str = r#"{
        "nats_url": "nats://localhost:4222",
        "stream_name": "flows",
        "listeners": [{"protocol":"netflow","listen_addr":"0.0.0.0:2055","subject":"flows.raw.netflow"}]
    }"#;

    fn env_of(vars: &[(&str, &str)]) -> impl Fn(&str) -> Option<OsString> + use<> {
        let vars: HashMap<String, OsString> = vars
            .iter()
            .map(|(k, v)| ((*k).to_string(), OsString::from(*v)))
            .collect();
        move |name| vars.get(name).cloned()
    }

    #[test]
    fn size_precedence_is_env_then_json_then_default() {
        let override_env = || {
            env_of(&[
                ("SERVICERADAR_JS_FLOWS_MAX_BYTES", "3221225472"),
                ("SERVICERADAR_JS_FLOWS_REPLICAS", "3"),
            ])
        };

        // Environment beats the JSON value.
        let config = Config::from_json_with_env(FLOWS_JSON_WITH_SIZE, override_env()).unwrap();
        assert_eq!(config.stream_max_bytes, 3 * GIB);
        assert_eq!(config.stream_replicas, 3);

        // Environment beats the compiled default.
        let config = Config::from_json_with_env(FLOWS_JSON_NO_SIZE, override_env()).unwrap();
        assert_eq!(config.stream_max_bytes, 3 * GIB);
        assert_eq!(config.stream_replicas, 3);

        // Without the environment, the JSON value, then the compiled default.
        let config = Config::from_json_with_env(FLOWS_JSON_WITH_SIZE, env_of(&[])).unwrap();
        assert_eq!(config.stream_max_bytes, GIB);
        assert_eq!(config.stream_replicas, 1);
        let config = Config::from_json_with_env(FLOWS_JSON_NO_SIZE, env_of(&[])).unwrap();
        assert_eq!(config.stream_max_bytes, 10 * GIB);
        assert_eq!(config.stream_replicas, 1);
    }

    #[test]
    fn empty_env_size_counts_as_unset() {
        for value in ["", "   "] {
            let config = Config::from_json_with_env(
                FLOWS_JSON_WITH_SIZE,
                env_of(&[
                    ("SERVICERADAR_JS_FLOWS_MAX_BYTES", value),
                    ("SERVICERADAR_JS_FLOWS_REPLICAS", value),
                ]),
            )
            .unwrap();
            assert_eq!(config.stream_max_bytes, GIB);
            assert_eq!(config.stream_replicas, 1);
        }
    }

    #[test]
    fn invalid_env_size_fails_naming_the_variable() {
        for (name, value) in [
            ("SERVICERADAR_JS_FLOWS_MAX_BYTES", "abc"),
            ("SERVICERADAR_JS_FLOWS_MAX_BYTES", "0"),
            ("SERVICERADAR_JS_FLOWS_MAX_BYTES", "-1"),
            ("SERVICERADAR_JS_FLOWS_MAX_BYTES", "1.5"),
            ("SERVICERADAR_JS_FLOWS_REPLICAS", "abc"),
            ("SERVICERADAR_JS_FLOWS_REPLICAS", "0"),
            ("SERVICERADAR_JS_FLOWS_REPLICAS", "1.5"),
        ] {
            let err = Config::from_json_with_env(FLOWS_JSON_WITH_SIZE, env_of(&[(name, value)]))
                .expect_err(&format!("{name}={value:?} must fail startup"));
            assert!(
                err.to_string().contains(name),
                "error for {name}={value:?} must name the variable, got: {err}"
            );
        }
    }
}

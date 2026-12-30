use serde::{Deserialize, Serialize};
use std::net::SocketAddr;
use std::num::NonZeroU64;
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    #[serde(default = "default_listen_addr")]
    pub listen_addr: String,
    #[serde(default = "default_read_buffer_bytes")]
    pub read_buffer_bytes: usize,
    #[serde(default = "default_max_frame_size_bytes")]
    pub max_frame_size_bytes: usize,
    #[serde(default = "default_max_connections")]
    pub max_connections: usize,
    /// Deadline for completing one BMP message, counted from its first byte to its
    /// last. It bounds a stalled or trickling frame, not the wait between messages. A new
    /// session must also deliver its first complete message within this deadline.
    #[serde(default = "default_read_timeout_secs")]
    pub read_timeout_secs: u64,
    /// Closes a session when no message starts for this long. Absent or `null` (the
    /// default) never closes an idle session: BMP has no keepalive, routers are silent
    /// between route changes, and statistics reports are optional and often 10+ minutes
    /// apart, so a dead immediate TCP peer (Envoy on the Gateway API path, not the
    /// router) is detected by TCP keepalive instead. When set, it must
    /// exceed the longest silence of every peer, such as its statistics interval.
    #[serde(default)]
    pub idle_timeout_secs: Option<NonZeroU64>,
    #[serde(default = "default_metrics_addr")]
    pub metrics_addr: String,
    #[serde(default = "default_publish_messages_per_second")]
    pub publish_messages_per_second: u64,
    #[serde(default = "default_publish_bytes_per_second")]
    pub publish_bytes_per_second: u64,
    #[serde(default = "default_stream_discard_policy")]
    pub stream_discard_policy: async_nats::jetstream::stream::DiscardPolicy,
    pub nats_url: String,
    #[serde(default)]
    pub nats_cert_policy_file: Option<String>,
    #[serde(default)]
    pub nats_cert_policy_local_leaf_file: Option<String>,
    #[serde(default)]
    pub nats_domain: Option<String>,
    #[serde(default)]
    pub nats_creds_file: Option<String>,
    #[serde(default = "default_nats_tls_required")]
    pub nats_tls_required: bool,
    #[serde(default)]
    pub nats_tls_first: bool,
    #[serde(default)]
    pub nats_tls_ca_cert_path: Option<String>,
    #[serde(default)]
    pub nats_tls_client_cert_path: Option<String>,
    #[serde(default)]
    pub nats_tls_client_key_path: Option<String>,
    #[serde(default = "default_stream_name")]
    pub stream_name: String,
    #[serde(default = "default_subject_prefix")]
    pub subject_prefix: String,
    #[serde(default = "default_peers_subject_prefix")]
    pub peers_subject_prefix: String,
    #[serde(default = "default_routers_subject_prefix")]
    pub routers_subject_prefix: String,
    #[serde(default = "default_router_heartbeat_interval_secs")]
    pub router_heartbeat_interval_secs: NonZeroU64,
    #[serde(default)]
    pub stream_subjects: Option<Vec<String>>,
    #[serde(default = "default_stream_max_bytes")]
    pub stream_max_bytes: i64,
    #[serde(default = "default_stream_replicas")]
    pub stream_replicas: usize,
    /// Upper bound on how long the stream keeps a record. Non-zero by type: a
    /// discard-new, limits-retained stream with no age limit never frees space once
    /// full, because acknowledgement does not remove limits-retained records.
    #[serde(default = "default_stream_max_age_secs")]
    pub stream_max_age_secs: NonZeroU64,
    #[serde(default = "default_publish_timeout_ms")]
    pub publish_timeout_ms: u64,
}

impl Config {
    /// Builds a configuration populated with the compiled defaults for the
    /// given NATS endpoint URL.
    pub fn new(nats_url: impl Into<String>) -> Self {
        Self {
            listen_addr: default_listen_addr(),
            read_buffer_bytes: default_read_buffer_bytes(),
            max_frame_size_bytes: default_max_frame_size_bytes(),
            max_connections: default_max_connections(),
            read_timeout_secs: default_read_timeout_secs(),
            idle_timeout_secs: None,
            metrics_addr: default_metrics_addr(),
            publish_messages_per_second: default_publish_messages_per_second(),
            publish_bytes_per_second: default_publish_bytes_per_second(),
            stream_discard_policy: default_stream_discard_policy(),
            nats_url: nats_url.into(),
            nats_cert_policy_file: None,
            nats_cert_policy_local_leaf_file: None,
            nats_domain: None,
            nats_creds_file: None,
            nats_tls_required: default_nats_tls_required(),
            nats_tls_first: false,
            nats_tls_ca_cert_path: None,
            nats_tls_client_cert_path: None,
            nats_tls_client_key_path: None,
            stream_name: default_stream_name(),
            subject_prefix: default_subject_prefix(),
            peers_subject_prefix: default_peers_subject_prefix(),
            routers_subject_prefix: default_routers_subject_prefix(),
            router_heartbeat_interval_secs: default_router_heartbeat_interval_secs(),
            stream_subjects: None,
            stream_max_bytes: default_stream_max_bytes(),
            stream_replicas: default_stream_replicas(),
            stream_max_age_secs: default_stream_max_age_secs(),
            publish_timeout_ms: default_publish_timeout_ms(),
        }
    }

    /// Loads the JSON config, applies the `SERVICERADAR_JS_<STREAM>_*` environment
    /// overrides and validates the result. Precedence is environment, then JSON, then
    /// the compiled default.
    pub fn from_file(path: &str) -> anyhow::Result<Self> {
        let content = std::fs::read_to_string(path)?;
        Self::from_json_with_env(&content, |name| std::env::var(name).ok())
    }

    fn from_json_with_env(
        content: &str,
        env: impl Fn(&str) -> Option<String>,
    ) -> anyhow::Result<Self> {
        let mut cfg: Config = serde_json::from_str(content)?;
        if cfg.stream_max_bytes <= 0 {
            log::warn!(
                "stream_max_bytes={} is not a finite size; using the default of {} bytes",
                cfg.stream_max_bytes,
                default_stream_max_bytes()
            );
            cfg.stream_max_bytes = default_stream_max_bytes();
        }
        cfg.apply_stream_env_overrides(env)?;
        cfg.validate()?;
        Ok(cfg)
    }

    /// Overrides `stream_max_bytes` and `stream_replicas` from
    /// `SERVICERADAR_JS_<STREAM>_MAX_BYTES` and `SERVICERADAR_JS_<STREAM>_REPLICAS`,
    /// where `<STREAM>` is `stream_name` upper-cased with every non-alphanumeric
    /// character replaced by `_`. An empty or whitespace-only value counts as unset; any
    /// other value that is not a positive integer is an error naming the variable.
    fn apply_stream_env_overrides(
        &mut self,
        env: impl Fn(&str) -> Option<String>,
    ) -> anyhow::Result<()> {
        let prefix = stream_env_prefix(&self.stream_name);

        let max_bytes_var = format!("{prefix}_MAX_BYTES");
        if let Some(raw) = env(&max_bytes_var).filter(|raw| !raw.trim().is_empty()) {
            self.stream_max_bytes = parse_positive_env::<i64>(&max_bytes_var, &raw)?;
        }

        let replicas_var = format!("{prefix}_REPLICAS");
        if let Some(raw) = env(&replicas_var).filter(|raw| !raw.trim().is_empty()) {
            self.stream_replicas = parse_positive_env::<usize>(&replicas_var, &raw)?;
        }

        Ok(())
    }

    pub fn validate(&self) -> anyhow::Result<()> {
        if self.listen_addr.trim().is_empty() {
            anyhow::bail!("listen_addr is required");
        }
        if self.listen_addr_parsed().is_err() {
            anyhow::bail!("listen_addr must be a valid host:port socket address");
        }
        if self.read_buffer_bytes == 0 {
            anyhow::bail!("read_buffer_bytes must be > 0");
        }
        if self.max_frame_size_bytes < 6 {
            anyhow::bail!("max_frame_size_bytes must be >= 6");
        }
        if self.max_connections == 0 || self.max_connections > tokio::sync::Semaphore::MAX_PERMITS {
            anyhow::bail!("max_connections must be a supported positive semaphore capacity");
        }
        if self.read_timeout_secs == 0 || self.read_timeout_secs > 86_400 {
            anyhow::bail!("read_timeout_secs must be in 1..=86400");
        }
        if self
            .idle_timeout_secs
            .is_some_and(|secs| secs.get() > MAX_IDLE_TIMEOUT_SECS)
        {
            anyhow::bail!("idle_timeout_secs must be in 1..={MAX_IDLE_TIMEOUT_SECS}");
        }
        if self.metrics_addr.parse::<SocketAddr>().is_err() {
            anyhow::bail!("metrics_addr must be a valid socket address");
        }
        if self.publish_messages_per_second == 0
            || self.publish_bytes_per_second == 0
            || self.publish_timeout_ms == 0
        {
            anyhow::bail!("publish budgets and timeout must be positive");
        }
        if self.nats_url.trim().is_empty() {
            anyhow::bail!("nats_url is required");
        }
        if self.stream_name.trim().is_empty() {
            anyhow::bail!("stream_name is required");
        }
        if self.subject_prefix.trim().is_empty() {
            anyhow::bail!("subject_prefix is required");
        }
        if self.peers_subject_prefix.trim().is_empty() {
            anyhow::bail!("peers_subject_prefix is required");
        }
        if self.routers_subject_prefix.trim().is_empty() {
            anyhow::bail!("routers_subject_prefix is required");
        }
        if self.router_heartbeat_interval_secs.get() > MAX_ROUTER_HEARTBEAT_INTERVAL_SECS {
            anyhow::bail!(
                "router_heartbeat_interval_secs must be in 1..={MAX_ROUTER_HEARTBEAT_INTERVAL_SECS}"
            );
        }
        if self.stream_replicas == 0 {
            anyhow::bail!("stream_replicas must be > 0");
        }
        Ok(())
    }

    pub fn idle_timeout(&self) -> Option<Duration> {
        self.idle_timeout_secs
            .map(|secs| Duration::from_secs(secs.get()))
    }

    pub fn stream_max_age(&self) -> Duration {
        Duration::from_secs(self.stream_max_age_secs.get())
    }

    pub fn router_heartbeat_interval(&self) -> Duration {
        Duration::from_secs(self.router_heartbeat_interval_secs.get())
    }

    pub fn listen_addr_parsed(&self) -> anyhow::Result<SocketAddr> {
        self.listen_addr
            .parse()
            .map_err(|e| anyhow::anyhow!("invalid listen_addr '{}': {}", self.listen_addr, e))
    }

    /// Sets `stream_discard_policy` from `"new"` or `"old"` (case-insensitive).
    pub fn set_stream_discard_policy(&mut self, value: &str) -> anyhow::Result<()> {
        match value.trim().to_ascii_lowercase().as_str() {
            "new" => {
                self.stream_discard_policy = async_nats::jetstream::stream::DiscardPolicy::New;
                Ok(())
            }
            "old" => {
                self.stream_discard_policy = async_nats::jetstream::stream::DiscardPolicy::Old;
                Ok(())
            }
            other => anyhow::bail!("stream_discard_policy must be 'new' or 'old', got {other:?}"),
        }
    }

    pub fn stream_subjects_resolved(&self) -> Vec<String> {
        let required = [
            format!("{}.>", self.subject_prefix.trim_end_matches('.')),
            format!("{}.>", self.peers_subject_prefix.trim_end_matches('.')),
            format!("{}.>", self.routers_subject_prefix.trim_end_matches('.')),
        ];
        let mut subjects = self.stream_subjects.clone().unwrap_or_default();

        for wildcard in required {
            if !subjects.iter().any(|v| v == &wildcard) {
                subjects.push(wildcard);
            }
        }

        subjects.sort();
        subjects.dedup();
        subjects
    }
}

fn stream_env_prefix(stream_name: &str) -> String {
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
    format!("SERVICERADAR_JS_{stream}")
}

fn parse_positive_env<T>(var: &str, raw: &str) -> anyhow::Result<T>
where
    T: std::str::FromStr + PartialOrd + Default,
{
    match raw.trim().parse::<T>() {
        Ok(value) if value > T::default() => Ok(value),
        _ => anyhow::bail!("{var} must be a positive integer, got {raw:?}"),
    }
}

const MAX_IDLE_TIMEOUT_SECS: u64 = 7 * 86_400;
const MAX_ROUTER_HEARTBEAT_INTERVAL_SECS: u64 = 3_600;

fn default_max_connections() -> usize {
    16
}
fn default_read_timeout_secs() -> u64 {
    30
}
fn default_metrics_addr() -> String {
    "0.0.0.0:9092".to_string()
}
fn default_publish_messages_per_second() -> u64 {
    1000
}
fn default_publish_bytes_per_second() -> u64 {
    4 * 1024 * 1024
}
fn default_stream_discard_policy() -> async_nats::jetstream::stream::DiscardPolicy {
    async_nats::jetstream::stream::DiscardPolicy::New
}

fn default_listen_addr() -> String {
    "0.0.0.0:11019".to_string()
}

fn default_read_buffer_bytes() -> usize {
    64 * 1024
}

fn default_max_frame_size_bytes() -> usize {
    16 * 1024 * 1024
}

fn default_stream_name() -> String {
    "ARANCINI_CAUSAL".to_string()
}

fn default_subject_prefix() -> String {
    "arancini.updates".to_string()
}

fn default_peers_subject_prefix() -> String {
    "arancini.peers".to_string()
}

fn default_routers_subject_prefix() -> String {
    "arancini.routers".to_string()
}

fn default_router_heartbeat_interval_secs() -> NonZeroU64 {
    const THIRTY_SECS: NonZeroU64 = NonZeroU64::new(30).unwrap();
    THIRTY_SECS
}

fn default_stream_max_bytes() -> i64 {
    10 * 1024 * 1024 * 1024
}

fn default_stream_replicas() -> usize {
    1
}

fn default_stream_max_age_secs() -> NonZeroU64 {
    const DAY: NonZeroU64 = NonZeroU64::new(24 * 60 * 60).unwrap();
    DAY
}

fn default_publish_timeout_ms() -> u64 {
    5_000
}

fn default_nats_tls_required() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    const GIB: i64 = 1024 * 1024 * 1024;

    fn json_with_stream(max_bytes: Option<i64>, replicas: Option<usize>) -> String {
        let mut value = serde_json::json!({ "nats_url": "nats://nats.example.com:4222" });
        if let Some(max_bytes) = max_bytes {
            value["stream_max_bytes"] = max_bytes.into();
        }
        if let Some(replicas) = replicas {
            value["stream_replicas"] = replicas.into();
        }
        value.to_string()
    }

    fn load(json: &str, vars: &[(&str, &str)]) -> anyhow::Result<Config> {
        let vars: HashMap<String, String> = vars
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        Config::from_json_with_env(json, |name| vars.get(name).cloned())
    }

    #[test]
    fn admission_defaults_and_invalid_limits_are_validated_at_load() {
        let cfg = load(&json_with_stream(None, None), &[]).unwrap();
        assert_eq!(cfg.max_connections, 16);
        assert_eq!(cfg.read_timeout_secs, 30);
        assert_eq!(
            cfg.idle_timeout(),
            None,
            "idle sessions are kept by default"
        );
        assert_eq!(cfg.stream_max_age(), Duration::from_secs(86_400));
        assert_eq!(
            cfg.stream_discard_policy,
            async_nats::jetstream::stream::DiscardPolicy::New
        );
        for field in [
            "max_connections",
            "read_timeout_secs",
            "publish_messages_per_second",
            "publish_bytes_per_second",
            "publish_timeout_ms",
            "stream_max_age_secs",
            "idle_timeout_secs",
        ] {
            let mut value = serde_json::json!({"nats_url": "nats://nats.example.com:4222"});
            value[field] = 0.into();
            assert!(
                load(&value.to_string(), &[]).is_err(),
                "{field} accepted zero"
            );
        }
        let invalid = serde_json::json!({"nats_url": "nats://nats.example.com:4222", "read_timeout_secs": 86401});
        assert!(load(&invalid.to_string(), &[]).is_err());
        let invalid = serde_json::json!({"nats_url": "nats://nats.example.com:4222", "idle_timeout_secs": 604_801});
        assert!(load(&invalid.to_string(), &[]).is_err());
        for (raw, expected) in [
            (serde_json::Value::Null, None),
            (3600.into(), Some(Duration::from_secs(3600))),
        ] {
            let value = serde_json::json!({"nats_url": "nats://nats.example.com:4222", "idle_timeout_secs": raw});
            assert_eq!(
                load(&value.to_string(), &[]).unwrap().idle_timeout(),
                expected
            );
        }
        let explicit = serde_json::json!({"nats_url": "nats://nats.example.com:4222", "stream_discard_policy": "old"});
        assert_eq!(
            load(&explicit.to_string(), &[])
                .unwrap()
                .stream_discard_policy,
            async_nats::jetstream::stream::DiscardPolicy::Old
        );
    }

    /// Environment, then JSON, then the compiled default, for each field on its own.
    #[test]
    fn stream_size_precedence_is_env_then_json_then_default() {
        let env_over_json = load(
            &json_with_stream(Some(GIB), Some(1)),
            &[
                ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "3221225472"),
                ("SERVICERADAR_JS_ARANCINI_CAUSAL_REPLICAS", "3"),
            ],
        )
        .expect("config loads");
        assert_eq!(env_over_json.stream_max_bytes, 3 * GIB);
        assert_eq!(env_over_json.stream_replicas, 3);

        let env_over_default = load(
            &json_with_stream(None, None),
            &[("SERVICERADAR_JS_ARANCINI_CAUSAL_REPLICAS", "3")],
        )
        .expect("config loads");
        assert_eq!(env_over_default.stream_replicas, 3);
        assert_eq!(
            env_over_default.stream_max_bytes,
            default_stream_max_bytes()
        );

        let json_over_default =
            load(&json_with_stream(Some(2 * GIB), Some(3)), &[]).expect("config loads");
        assert_eq!(json_over_default.stream_max_bytes, 2 * GIB);
        assert_eq!(json_over_default.stream_replicas, 3);
    }

    #[test]
    fn env_variable_name_follows_configured_stream_name() {
        let json = serde_json::json!({
            "nats_url": "nats://nats.example.com:4222",
            "stream_name": "bgp-updates.v2",
            "stream_max_bytes": GIB,
        })
        .to_string();

        let cfg = load(
            &json,
            &[
                ("SERVICERADAR_JS_BGP_UPDATES_V2_MAX_BYTES", "4096"),
                ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "8192"),
            ],
        )
        .expect("config loads");

        assert_eq!(cfg.stream_max_bytes, 4096);
    }

    #[test]
    fn invalid_env_values_fail_naming_the_variable() {
        for (var, raw) in [
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "abc"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "0"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "-1"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "2G"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", "1.5"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_REPLICAS", "abc"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_REPLICAS", "0"),
            ("SERVICERADAR_JS_ARANCINI_CAUSAL_REPLICAS", "-3"),
        ] {
            let err = load(&json_with_stream(Some(GIB), Some(1)), &[(var, raw)])
                .expect_err(&format!("{var}={raw:?} must fail"));
            assert!(
                err.to_string().contains(var),
                "error for {var}={raw:?} must name the variable, got: {err}"
            );
        }
    }

    #[test]
    fn empty_env_values_count_as_unset() {
        for raw in ["", "   "] {
            let cfg = load(
                &json_with_stream(Some(2 * GIB), Some(3)),
                &[
                    ("SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES", raw),
                    ("SERVICERADAR_JS_ARANCINI_CAUSAL_REPLICAS", raw),
                ],
            )
            .expect("config loads");
            assert_eq!(cfg.stream_max_bytes, 2 * GIB);
            assert_eq!(cfg.stream_replicas, 3);
        }
    }

    #[test]
    fn non_positive_json_stream_size_falls_back_to_the_default() {
        for max_bytes in [-1, 0] {
            let cfg = load(&json_with_stream(Some(max_bytes), None), &[]).expect("config loads");
            assert_eq!(cfg.stream_max_bytes, default_stream_max_bytes());
        }
    }
}

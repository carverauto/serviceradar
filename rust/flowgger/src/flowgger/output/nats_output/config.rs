use super::*;
pub struct NATSOutput {
    pub(super) cfg: NATSConfig,
    pub(super) workers: u32,
}

#[derive(Clone)]
pub(super) struct NATSConfig {
    pub(super) url: String,
    pub(super) domain: Option<String>,
    pub(super) subject: String,
    pub(super) stream: String,
    pub(super) stream_replicas: usize,
    /// Size the operator set for the stream, if any.
    pub(super) stream_max_bytes: Option<i64>,
    pub(super) timeout: Duration,
    pub(super) tls_cert: Option<PathBuf>,
    pub(super) tls_key: Option<PathBuf>,
    pub(super) tls_ca: Option<PathBuf>,
    pub(super) cert_policy_file: Option<PathBuf>,
    pub(super) cert_policy_local_leaf_file: Option<PathBuf>,
    pub(super) creds_file: Option<PathBuf>,
    pub(super) connect_attempts: u32,
    pub(super) connect_initial_backoff: Duration,
    pub(super) connect_max_backoff: Duration,
    pub(super) max_inflight: usize,
    pub(super) max_inflight_bytes: usize,
    pub(super) limits: Limits,
}

// Zero has meaning for retry counts and delays. Reject out-of-range
// values before a narrowing cast can change the retry policy.
fn unsigned<T: TryFrom<i64>>(cfg: &Config, key: &str, default: T) -> T {
    let Some(value) = cfg.lookup(key) else {
        return default;
    };
    value
        .as_integer()
        .and_then(|n| T::try_from(n).ok())
        .unwrap_or_else(|| panic!("{key} must be a nonnegative integer in range"))
}

impl NATSOutput {
    pub fn new(cfg: &Config) -> Self {
        // ---- mandatory ----
        let url = cfg
            .lookup("output.nats_url")
            .expect("output.nats_url is required")
            .as_str()
            .unwrap()
            .to_owned();
        let domain = cfg.lookup("output.nats_domain").map(|value| {
            value
                .as_str()
                .expect("output.nats_domain must be a string")
                .to_owned()
        });
        let subject = cfg
            .lookup("output.nats_subject")
            .map_or("logs.normalized.syslog", |v| {
                v.as_str().expect("output.nats_subject must be a string")
            });
        assert_eq!(
            subject, "logs.normalized.syslog",
            "output.nats_subject must be logs.normalized.syslog"
        );
        let subject = subject.to_owned();

        // ---- optional w/ sane defaults ----
        let stream = cfg
            .lookup("output.nats_stream")
            .map_or("events".into(), |v| v.as_str().unwrap().to_owned());
        let stream_replicas = unsigned(cfg, "output.nats_stream_replicas", 1);
        let stream_max_bytes =
            nats_stream_limit::configured_max_bytes(&stream, |name| std::env::var_os(name))
                .unwrap_or_else(|error| panic!("{error}"));
        let timeout =
            Duration::from_millis(positive_size(cfg, "output.nats_timeout", 30_000) as u64);

        let cert_policy_file = cfg.lookup("output.nats_cert_policy_file").map(|v| {
            PathBuf::from(
                v.as_str()
                    .expect("output.nats_cert_policy_file must be a path"),
            )
        });
        let cert_policy_local_leaf_file = cfg
            .lookup("output.nats_cert_policy_local_leaf_file")
            .map(|v| {
                PathBuf::from(
                    v.as_str()
                        .expect("output.nats_cert_policy_local_leaf_file must be a path"),
                )
            });
        let tls_cert = cfg
            .lookup("output.nats_tls_cert")
            .map(|v| PathBuf::from(v.as_str().unwrap()));
        let tls_key = cfg
            .lookup("output.nats_tls_key")
            .map(|v| PathBuf::from(v.as_str().unwrap()));
        let tls_ca = cfg
            .lookup("output.nats_tls_ca_file")
            .map(|v| PathBuf::from(v.as_str().unwrap()));
        let creds_file = cfg.lookup("output.nats_creds_file").and_then(|v| {
            let value = v.as_str().unwrap().trim();
            if value.is_empty() {
                None
            } else {
                Some(PathBuf::from(value))
            }
        });

        let workers = u32::try_from(positive_size(cfg, "output.nats_threads", 1))
            .expect("output.nats_threads exceeds the supported range");
        let connect_attempts = unsigned(cfg, "output.nats_connect_attempts", 0);
        let mut connect_initial_backoff =
            Duration::from_millis(unsigned(cfg, "output.nats_connect_initial_backoff_ms", 500));
        let mut connect_max_backoff =
            Duration::from_millis(unsigned(cfg, "output.nats_connect_max_backoff_ms", 30_000));
        if connect_initial_backoff.is_zero() {
            connect_initial_backoff = Duration::from_millis(1);
        }
        if connect_max_backoff.is_zero() {
            connect_max_backoff = connect_initial_backoff;
        }

        let max_inflight_bytes =
            positive_size(cfg, "output.nats_max_inflight_bytes", 8 * 1024 * 1024);
        let limits = Limits {
            records: positive_size(cfg, "output.nats_batch_max_records", 256),
            bytes: positive_size(cfg, "output.nats_batch_max_bytes", 256 * 1024)
                .min(max_inflight_bytes),
            age: Duration::from_millis(
                positive_size(cfg, "output.nats_batch_max_age_ms", 100) as u64
            ),
        };
        Self {
            cfg: NATSConfig {
                url,
                domain,
                subject,
                stream,
                stream_replicas,
                stream_max_bytes,
                timeout,
                tls_cert,
                tls_key,
                tls_ca,
                cert_policy_file,
                cert_policy_local_leaf_file,
                creds_file,
                connect_attempts,
                connect_initial_backoff,
                connect_max_backoff,
                max_inflight: positive_size(cfg, "output.nats_max_inflight", 32),
                max_inflight_bytes,
                limits,
            },
            workers,
        }
    }
}

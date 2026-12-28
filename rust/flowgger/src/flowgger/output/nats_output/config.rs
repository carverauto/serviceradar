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
        assert!(
            subject
                .strip_prefix("logs.normalized.")
                .is_some_and(|token| !token.is_empty()
                    && token
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))),
            "output.nats_subject must be logs.normalized.<source>"
        );
        let subject = subject.to_owned();

        // ---- optional w/ sane defaults ----
        let stream = cfg
            .lookup("output.nats_stream")
            .map_or("events".into(), |v| v.as_str().unwrap().to_owned());
        let stream_replicas = cfg
            .lookup("output.nats_stream_replicas")
            .map_or(1, |v| v.as_integer().unwrap() as usize);
        let stream_max_bytes =
            nats_stream_limit::configured_max_bytes(&stream, |name| std::env::var_os(name))
                .unwrap_or_else(|error| panic!("{error}"));
        let timeout = Duration::from_millis(
            cfg.lookup("output.nats_timeout")
                .map_or(30_000, |v| v.as_integer().unwrap() as u64),
        );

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

        let workers = cfg
            .lookup("output.nats_threads")
            .map_or(1, |v| v.as_integer().unwrap() as u32);
        let connect_attempts = cfg
            .lookup("output.nats_connect_attempts")
            .map_or(0, |v| v.as_integer().unwrap() as u32);
        let mut connect_initial_backoff = Duration::from_millis(
            cfg.lookup("output.nats_connect_initial_backoff_ms")
                .map_or(500, |v| v.as_integer().unwrap() as u64),
        );
        let mut connect_max_backoff = Duration::from_millis(
            cfg.lookup("output.nats_connect_max_backoff_ms")
                .map_or(30_000, |v| v.as_integer().unwrap() as u64),
        );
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

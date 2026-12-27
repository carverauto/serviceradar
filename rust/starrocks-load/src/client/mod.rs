//! StarRocks Stream Load client with redirects, reconciliation, and classification.

mod reconcile;

use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use thiserror::Error;
use tokio::time::Instant;
use tracing::warn;

pub use self::reconcile::{LoadState, StreamLoadResponse};
use self::reconcile::{follow_redirect, http_status_err, is_redirect, retry_delay};
use crate::body::{LoadBody, LoadFormat};
use crate::classify::{
    AdmissionError, LoadErrorClass, classify_admission_error, classify_transport_error,
};
use crate::http_conn::{ConnError, ConnectionPool, ParsedUrl};

/// Configuration for [`StreamLoadClient`].
#[derive(Clone)]
pub struct StreamLoadConfig {
    /// StarRocks FE HTTP base URL (e.g. `http://127.0.0.1:8030`).
    pub fe_url: String,
    /// Target database name.
    pub database: String,
    /// Basic auth username.
    pub user: String,
    /// Basic auth password.
    pub password: String,
    /// TCP/TLS connect timeout.
    pub connect_timeout: Duration,
    /// Wait time for `100 Continue` before proceeding (RFC 9110 §15.2.1).
    pub continue_wait: Duration,
    /// Default timeout for a single Stream Load HTTP exchange.
    pub request_timeout: Duration,
    /// Total budget covering retries and in-flight label reconciliation.
    pub retry_budget: Duration,
    /// Maximum FE -> BE redirects followed per load attempt.
    pub max_redirects: usize,
    /// Maximum follower -> leader redirects followed on `get_load_state`.
    pub max_state_redirects: usize,
    /// Maximum load attempts for retryable transport failures.
    pub max_attempts: usize,
    /// Initial poll interval when a label is in `PREPARE`/`PREPARED`/`LOADING`.
    pub in_flight_poll_initial: Duration,
    /// Maximum poll interval when waiting for an in-flight label.
    pub in_flight_poll_max: Duration,
    /// Maximum idle keep-alive connections kept per `(scheme, host, port)`.
    pub max_idle_per_authority: usize,
    /// Optional TLS configuration for `https://` endpoints.
    pub tls_config: Option<Arc<rustls::ClientConfig>>,
}

impl std::fmt::Debug for StreamLoadConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StreamLoadConfig")
            .field("fe_url", &self.fe_url)
            .field("database", &self.database)
            .field("user", &self.user)
            .field("password", &"<redacted>")
            .field("connect_timeout", &self.connect_timeout)
            .field("continue_wait", &self.continue_wait)
            .field("request_timeout", &self.request_timeout)
            .field("retry_budget", &self.retry_budget)
            .field("max_redirects", &self.max_redirects)
            .field("max_state_redirects", &self.max_state_redirects)
            .field("max_attempts", &self.max_attempts)
            .field("max_idle_per_authority", &self.max_idle_per_authority)
            .field("has_tls_config", &self.tls_config.is_some())
            .finish()
    }
}

impl StreamLoadConfig {
    /// Creates a config with defaults matching the Elixir `StreamLoad` budgets.
    #[must_use]
    pub fn new(
        fe_url: impl Into<String>,
        database: impl Into<String>,
        user: impl Into<String>,
        password: impl Into<String>,
    ) -> Self {
        Self {
            fe_url: fe_url.into(),
            database: database.into(),
            user: user.into(),
            password: password.into(),
            connect_timeout: Duration::from_secs(5),
            continue_wait: Duration::from_secs(3),
            request_timeout: Duration::from_secs(60),
            retry_budget: Duration::from_secs(90),
            max_redirects: 3,
            max_state_redirects: 3,
            max_attempts: 3,
            in_flight_poll_initial: Duration::from_millis(200),
            in_flight_poll_max: Duration::from_secs(2),
            max_idle_per_authority: 8,
            tls_config: None,
        }
    }
}

/// Per-load HTTP header options.
#[derive(Debug, Clone, Default)]
pub struct LoadOptions {
    pub strip_outer_array: Option<bool>,
    pub read_json_by_line: Option<bool>,
    pub jsonpaths: Option<String>,
    pub columns: Option<Vec<String>>,
    pub partial_update: bool,
    pub merge_condition: Option<String>,
    pub extra_headers: Vec<(String, String)>,
    pub request_timeout: Option<Duration>,
}

/// Successful (or data-rejected) outcome of a Stream Load call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoadOutcome {
    /// Rows are durably committed (or reconciled as `COMMITTED`/`VISIBLE`).
    Committed {
        label: String,
        loaded_rows: u64,
        txn_id: Option<i64>,
        reconciled: bool,
    },
    /// StarRocks filtered or rejected rows because of their data; the coalescer
    /// should bisect by source message to isolate poison records.
    DataRejected {
        label: String,
        filtered_rows: u64,
        loaded_rows: u64,
        message: String,
        error_url: Option<String>,
    },
}

/// Errors returned by [`StreamLoadClient`].
#[derive(Debug, Error)]
pub enum LoadError {
    #[error("starrocks overload for label {label}: {message}")]
    Overload {
        label: String,
        status: Option<u16>,
        message: String,
    },
    #[error("starrocks transient failure for label {label}: {message}")]
    Transient { label: String, message: String },
    #[error("starrocks data error for label {label}: {message}")]
    DataError { label: String, message: String },
    #[error("starrocks row count mismatch for label {label}: loaded={loaded} expected={expected}")]
    RowCountMismatch {
        label: String,
        loaded: u64,
        expected: u64,
    },
    #[error("starrocks label aborted: {label}")]
    LabelAborted { label: String },
    #[error(
        "starrocks label unresolved for table {table} label {label} (last_state={last_state:?})"
    )]
    UnresolvedLabel {
        label: String,
        table: String,
        last_state: Option<String>,
    },
    #[error("invalid starrocks response for label {label}: {message}")]
    InvalidResponse { label: String, message: String },
    #[error("invalid starrocks URL: {0}")]
    InvalidUrl(String),
    #[error("invalid starrocks request header: {0}")]
    InvalidHeader(String),
    #[error("admission refused: {0:?}")]
    Admission(AdmissionError),
}

impl LoadError {
    /// Returns the error's retry / admission classification.
    #[must_use]
    pub fn class(&self) -> LoadErrorClass {
        match self {
            Self::Overload { .. } => LoadErrorClass::Overload,
            Self::DataError { .. } => LoadErrorClass::DataError,
            Self::Transient { .. }
            | Self::LabelAborted { .. }
            | Self::UnresolvedLabel { .. }
            | Self::RowCountMismatch { .. }
            | Self::InvalidResponse { .. }
            | Self::InvalidUrl(_)
            | Self::InvalidHeader(_) => LoadErrorClass::Transient,
            Self::Admission(err) => classify_admission_error(*err),
        }
    }
}

/// Async StarRocks Stream Load client with per-authority HTTP/1.1 keep-alive pooling.
pub struct StreamLoadClient {
    config: StreamLoadConfig,
    fe_base: ParsedUrl,
    auth_header: String,
    pool: ConnectionPool,
}

impl StreamLoadClient {
    /// Constructs a client for the given FE configuration.
    pub fn new(config: StreamLoadConfig) -> Result<Self, LoadError> {
        let fe_trimmed = config.fe_url.trim_end_matches('/').to_owned();
        let fe_base = ParsedUrl::parse(&fe_trimmed).map_err(LoadError::InvalidUrl)?;
        let raw_auth = format!("{}:{}", config.user, config.password);
        let auth_header = format!("Basic {}", BASE64_STANDARD.encode(raw_auth.as_bytes()));
        let pool = ConnectionPool::new(
            config.max_idle_per_authority,
            config.connect_timeout,
            config.tls_config.clone(),
        );
        Ok(Self {
            config: StreamLoadConfig {
                fe_url: fe_trimmed,
                ..config
            },
            fe_base,
            auth_header,
            pool,
        })
    }

    /// Loads `body` into `table` with redirect handling, label reconciliation,
    /// and bounded retries for transient transport failures.
    ///
    /// `Overload` failures are returned immediately without retrying so the
    /// caller can apply backpressure and halve AIMD concurrency.
    pub async fn load(
        &self,
        table: &str,
        body: &LoadBody,
        opts: &LoadOptions,
    ) -> Result<LoadOutcome, LoadError> {
        let budget = opts.request_timeout.map_or(self.config.retry_budget, |t| {
            t.min(self.config.retry_budget)
        });
        let deadline = Instant::now() + budget;
        let max_attempts = self.config.max_attempts.max(1);
        let base_label = body.label.clone();
        let mut active_label = base_label.clone();

        for attempt in 1..=max_attempts {
            let result = self
                .load_once(table, &active_label, body, opts, deadline)
                .await;
            match result {
                Ok(outcome) => return Ok(outcome),
                Err(err) => {
                    let retryable = matches!(err.class(), LoadErrorClass::Transient);
                    let delay = retry_delay(attempt);
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if !retryable || attempt >= max_attempts || remaining <= delay {
                        return Err(err);
                    }
                    warn!(
                        table,
                        label = %active_label,
                        attempt,
                        max_attempts,
                        error = %err,
                        "retrying StarRocks Stream Load attempt"
                    );
                    if matches!(err, LoadError::LabelAborted { .. }) {
                        // Deterministic disambiguated label so retries stay idempotent.
                        active_label = format!("{base_label}-a{}", attempt + 1);
                    }
                    tokio::time::sleep(delay).await;
                }
            }
        }

        unreachable!("loop always returns on final attempt")
    }

    async fn load_once(
        &self,
        table: &str,
        label: &str,
        body: &LoadBody,
        opts: &LoadOptions,
        deadline: Instant,
    ) -> Result<LoadOutcome, LoadError> {
        let initial_url = format!(
            "{}/api/{}/{}/_stream_load",
            self.config.fe_url, self.config.database, table
        );
        let mut current = ParsedUrl::parse(&initial_url).map_err(LoadError::InvalidUrl)?;
        let headers = self.build_headers(label, body, opts);
        let per_req_deadline = opts
            .request_timeout
            .map_or(deadline, |t| (Instant::now() + t).min(deadline));

        for redirects_left in (0..=self.config.max_redirects).rev() {
            let sent = self
                .pool
                .send(
                    &current,
                    "PUT",
                    &headers,
                    Some(&body.bytes),
                    true,
                    self.config.continue_wait,
                    per_req_deadline,
                )
                .await;

            let resp = match sent {
                Ok(r) => r,
                Err(ConnError::AfterBodySend(msg)) => {
                    warn!(
                        table,
                        label,
                        error = %msg,
                        "connection dropped after sending body; reconciling load state"
                    );
                    return self
                        .reconcile_label(table, label, body.row_count as u64, deadline)
                        .await;
                }
                Err(ConnError::BeforeBodySend(msg)) => {
                    let _ = classify_transport_error(&msg);
                    return Err(LoadError::Transient {
                        label: label.to_owned(),
                        message: msg,
                    });
                }
                Err(ConnError::InvalidUrl(msg)) => return Err(LoadError::InvalidUrl(msg)),
                Err(ConnError::InvalidHeader(msg)) => return Err(LoadError::InvalidHeader(msg)),
            };

            if is_redirect(resp.status) {
                current = follow_redirect(label, &current, &resp, redirects_left)?;
                continue;
            }

            if !(200..300).contains(&resp.status) {
                let msg = String::from_utf8_lossy(&resp.body).into_owned();
                return Err(http_status_err(label, resp.status, msg));
            }

            return self
                .interpret_response(table, label, body.row_count as u64, &resp.body, deadline)
                .await;
        }

        Err(LoadError::Transient {
            label: label.to_owned(),
            message: "too many Stream Load redirects".to_owned(),
        })
    }

    fn build_headers(
        &self,
        label: &str,
        body: &LoadBody,
        opts: &LoadOptions,
    ) -> Vec<(String, String)> {
        let mut headers = Vec::with_capacity(14 + opts.extra_headers.len());
        headers.push(("authorization".to_owned(), self.auth_header.clone()));
        headers.push((
            "content-type".to_owned(),
            body.format.content_type().to_owned(),
        ));
        headers.push(("format".to_owned(), body.format.header_value().to_owned()));
        headers.push(("label".to_owned(), label.to_owned()));

        match &body.format {
            LoadFormat::NdJson => {
                if opts.strip_outer_array == Some(true) {
                    headers.push(("strip_outer_array".to_owned(), "true".to_owned()));
                } else if opts.read_json_by_line.unwrap_or(true) {
                    headers.push(("read_json_by_line".to_owned(), "true".to_owned()));
                }
            }
            LoadFormat::Csv {
                column_separator,
                row_delimiter,
            } => {
                headers.push((
                    "column_separator".to_owned(),
                    hex_separator(column_separator),
                ));
                headers.push(("row_delimiter".to_owned(), hex_separator(row_delimiter)));
            }
        }

        if let Some(comp) = body.compression_header() {
            headers.push(("compression".to_owned(), comp.to_owned()));
        }
        if let Some(jp) = &opts.jsonpaths {
            headers.push(("jsonpaths".to_owned(), jp.clone()));
        }
        if let Some(cols) = &opts.columns
            && !cols.is_empty()
        {
            let formatted = cols
                .iter()
                .map(|c| format_column_spec(c))
                .collect::<Vec<_>>()
                .join(",");
            headers.push(("columns".to_owned(), formatted));
        }
        if opts.partial_update {
            headers.push(("partial_update".to_owned(), "true".to_owned()));
        }
        if let Some(mc) = &opts.merge_condition {
            headers.push(("merge_condition".to_owned(), mc.clone()));
        }
        for (k, v) in &opts.extra_headers {
            headers.push((k.clone(), v.clone()));
        }

        headers
    }
}

fn format_column_spec(spec: &str) -> String {
    let trimmed = spec.trim();
    if let Some((lhs, rhs)) = trimmed.split_once('=') {
        let lhs = lhs.trim();
        if is_plain_identifier(lhs) {
            return format!("`{lhs}`={}", rhs.trim_start());
        }
        return trimmed.to_owned();
    }
    if is_plain_identifier(trimmed) {
        format!("`{trimmed}`")
    } else {
        trimmed.to_owned()
    }
}

fn is_plain_identifier(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn hex_separator(raw: &str) -> String {
    format!("\\x{}", hex::encode(raw.as_bytes()))
}

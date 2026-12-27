//! Error classification ported from `ServiceRadar.Analytics.StarRocks.StreamLoad.transient?/1` (#7833).

/// Classification of a failed StarRocks Stream Load attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LoadErrorClass {
    /// Warehouse saturation / backpressure (e.g. `too many versions`, memory
    /// limit, HTTP 429/503, admission refusal). Caller backs off and halves
    /// AIMD concurrency without terminating the JetStream message.
    Overload,
    /// Transport / availability failure (connection reset/refused/timeout/EOF,
    /// HTTP 408/500/502/504, `PUBLISH_TIMEOUT`, `PREPARE`). Caller retries
    /// without lowering concurrency and never terminates the JetStream message.
    Transient,
    /// Fault in the payload itself (parse error, schema mismatch, filtered
    /// rows, value out of range). Coalescer bisects to isolate poison messages.
    DataError,
}

impl LoadErrorClass {
    /// Returns `true` when retrying the same rows later can succeed.
    #[must_use]
    pub fn is_retryable(self) -> bool {
        matches!(self, Self::Overload | Self::Transient)
    }
}

/// Admission control refusal reasons matching Elixir `LoadAdmission`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AdmissionError {
    Unavailable,
    Full,
    Timeout,
}

/// Substrings emitted by StarRocks when the warehouse is overloaded.
///
/// Note: `"exceed http cuncurrent limit"` is StarRocks' own historical spelling.
pub const OVERLOAD_FAIL_MESSAGES: &[&str] = &[
    "too many versions",
    "current running txns on db",
    "running txn",
    "memory limit exceeded",
    "memory limit",
    "memory of process exceed limit",
    "memory of query_pool exceed limit",
    "memory of load exceed limit",
    "memory usage exceeds the limit",
    "mem usage has exceed the limit of",
    "exceed http cuncurrent limit",
    "exceed http concurrent limit",
];

/// Substrings emitted by StarRocks when a coordinator or FE cannot be reached
/// or is shutting down (nothing persisted).
pub const TRANSPORT_FAIL_MESSAGES: &[&str] = &[
    "couldn't open transport for",
    "could not resolve host for client socket",
    "fail to read from socket",
    "no more data to read",
    "service is shutting down",
    "connection refused",
    "connection reset",
    "broken pipe",
    "unexpected eof",
    "publish_timeout",
    "publish timeout",
];

/// Returns `true` if `message` matches any StarRocks overload fragment (case-insensitive).
#[must_use]
pub fn is_overload_message(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    OVERLOAD_FAIL_MESSAGES
        .iter()
        .any(|frag| lower.contains(frag))
}

/// Returns `true` if `message` matches any StarRocks transport fragment (case-insensitive).
#[must_use]
pub fn is_transport_message(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    TRANSPORT_FAIL_MESSAGES
        .iter()
        .any(|frag| lower.contains(frag))
}

/// Classifies an HTTP status code returned by FE or BE.
#[must_use]
pub fn classify_http_status(status: u16) -> LoadErrorClass {
    match status {
        429 | 503 => LoadErrorClass::Overload,
        _ => LoadErrorClass::Transient,
    }
}

/// Classifies a StarRocks admission refusal.
#[must_use]
pub fn classify_admission_error(_err: AdmissionError) -> LoadErrorClass {
    LoadErrorClass::Overload
}

/// Classifies a transport-level failure (socket reset, timeout, DNS, EOF).
#[must_use]
pub fn classify_transport_error(_message: &str) -> LoadErrorClass {
    LoadErrorClass::Transient
}

/// Classifies a Stream Load JSON `Status` + `Message` pair.
#[must_use]
pub fn classify_load_status(status: &str, message: &str) -> LoadErrorClass {
    let status_upper = status.trim().to_ascii_uppercase();
    match status_upper.as_str() {
        "PUBLISH TIMEOUT" | "PUBLISH_TIMEOUT" | "PREPARE" | "PREPARED" | "LOADING" => {
            return LoadErrorClass::Transient;
        }
        _ => {}
    }

    if is_overload_message(message) {
        LoadErrorClass::Overload
    } else if status_upper == "FAIL" && !is_transport_message(message) {
        let lower = message.to_ascii_lowercase();
        if [
            "too many filtered rows",
            "quality not good enough to show",
            "value out of range for column",
            "parse error: invalid row",
            "strict mode violation",
        ].iter().any(|fragment| lower.contains(fragment)) {
            LoadErrorClass::DataError
        } else {
            LoadErrorClass::Transient
        }
    } else {
        LoadErrorClass::Transient
    }
}

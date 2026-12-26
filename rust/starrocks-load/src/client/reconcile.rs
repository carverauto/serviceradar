//! Stream Load response parsing, state polling, and label reconciliation.

use std::time::Duration;

use serde::Deserialize;
use tokio::time::Instant;

use super::{LoadError, LoadOutcome, StreamLoadClient};
use crate::classify::{LoadErrorClass, classify_http_status, classify_load_status};
use crate::http_conn::{ConnError, HttpResponse, ParsedUrl};

/// Raw JSON response emitted by StarRocks Stream Load.
#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "PascalCase")]
pub struct StreamLoadResponse {
    #[serde(default)]
    pub txn_id: Option<i64>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub existing_job_status: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub number_total_rows: u64,
    #[serde(default)]
    pub number_loaded_rows: u64,
    #[serde(default)]
    pub number_filtered_rows: u64,
    #[serde(default)]
    pub number_unselected_rows: u64,
    #[serde(default)]
    pub load_bytes: u64,
    #[serde(default)]
    pub load_time_ms: u64,
    #[serde(rename = "ErrorURL", default)]
    pub error_url: Option<String>,
}

/// Parsed transaction state from `/api/{db}/get_load_state`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoadState {
    Visible,
    Committed,
    Prepare,
    Prepared,
    Loading,
    Aborted,
    Unknown,
    Other(String),
}

impl LoadState {
    #[must_use]
    pub fn from_api_str(raw: &str) -> Self {
        match raw.trim().to_ascii_uppercase().as_str() {
            "VISIBLE" => Self::Visible,
            "COMMITTED" => Self::Committed,
            "PREPARE" => Self::Prepare,
            "PREPARED" => Self::Prepared,
            "LOADING" => Self::Loading,
            "ABORTED" => Self::Aborted,
            "UNKNOWN" => Self::Unknown,
            other => Self::Other(other.to_owned()),
        }
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        matches!(self, Self::Visible | Self::Committed)
    }

    #[must_use]
    pub fn is_in_flight(&self) -> bool {
        matches!(self, Self::Prepare | Self::Prepared | Self::Loading)
    }
}

#[derive(Deserialize)]
struct LoadStateApiResponse {
    #[serde(default)]
    state: Option<String>,
}

impl StreamLoadClient {
    /// Queries `/api/{database}/get_load_state?label={label}` on the FE (following
    /// follower -> leader redirects only onto the configured FE port).
    pub async fn get_load_state(&self, label: &str) -> Result<LoadState, LoadError> {
        let deadline = Instant::now() + self.config.request_timeout;
        self.get_load_state_with_deadline(label, deadline).await
    }

    async fn get_load_state_with_deadline(
        &self,
        label: &str,
        deadline: Instant,
    ) -> Result<LoadState, LoadError> {
        let initial_url = format!(
            "{}/api/{}/get_load_state?label={}",
            self.config.fe_url, self.config.database, label
        );
        let mut current = ParsedUrl::parse(&initial_url).map_err(LoadError::InvalidUrl)?;
        let headers = vec![
            ("authorization".to_owned(), self.auth_header.clone()),
            ("accept".to_owned(), "application/json".to_owned()),
        ];

        for redirects_left in (0..=self.config.max_state_redirects).rev() {
            let resp = self
                .pool
                .send(
                    &current,
                    "GET",
                    &headers,
                    None,
                    false,
                    Duration::ZERO,
                    deadline,
                )
                .await
                .map_err(|e| conn_err_to_load_err(label, e))?;

            if is_redirect(resp.status) {
                let next = follow_redirect(label, &current, &resp, redirects_left)?;
                // Only steer Basic Auth credentials to another node on the FE port.
                if next.authority.port != self.fe_base.authority.port {
                    return Err(LoadError::UnresolvedLabel {
                        label: label.to_owned(),
                        table: String::new(),
                        last_state: Some(format!("rejected_redirect_port:{}", next.authority.port)),
                    });
                }
                current = next;
                continue;
            }

            if !(200..300).contains(&resp.status) {
                let msg = String::from_utf8_lossy(&resp.body).into_owned();
                return Err(http_status_err(label, resp.status, msg));
            }

            let parsed: LoadStateApiResponse =
                serde_json::from_slice(&resp.body).map_err(|e| LoadError::InvalidResponse {
                    label: label.to_owned(),
                    message: format!("invalid get_load_state JSON: {e}"),
                })?;
            return match parsed.state {
                Some(s) => Ok(LoadState::from_api_str(&s)),
                None => Ok(LoadState::Unknown),
            };
        }

        Err(LoadError::Transient {
            label: label.to_owned(),
            message: "too many get_load_state redirects".to_owned(),
        })
    }

    pub(super) async fn interpret_response(
        &self,
        table: &str,
        label: &str,
        expected_rows: u64,
        raw_body: &[u8],
        deadline: Instant,
    ) -> Result<LoadOutcome, LoadError> {
        let payload: StreamLoadResponse =
            serde_json::from_slice(raw_body).map_err(|e| LoadError::InvalidResponse {
                label: label.to_owned(),
                message: format!("invalid JSON: {e}"),
            })?;
        let message = payload.message.clone().unwrap_or_default();
        let status_upper = payload.status.trim().to_ascii_uppercase();

        if status_upper == "SUCCESS" {
            if payload.number_filtered_rows > 0 {
                return Ok(LoadOutcome::DataRejected {
                    label: label.to_owned(),
                    filtered_rows: payload.number_filtered_rows,
                    loaded_rows: payload.number_loaded_rows,
                    message,
                    error_url: payload.error_url,
                });
            }
            if payload.number_loaded_rows != expected_rows {
                return Err(LoadError::RowCountMismatch {
                    label: label.to_owned(),
                    loaded: payload.number_loaded_rows,
                    expected: expected_rows,
                });
            }
            return Ok(LoadOutcome::Committed {
                label: label.to_owned(),
                loaded_rows: payload.number_loaded_rows,
                txn_id: payload.txn_id,
                reconciled: false,
            });
        }

        if needs_reconcile(&status_upper, &message) {
            return self
                .reconcile_label(table, label, expected_rows, deadline)
                .await;
        }

        let class = classify_load_status(&payload.status, &message);
        if class == LoadErrorClass::DataError && payload.number_filtered_rows > 0 {
            return Ok(LoadOutcome::DataRejected {
                label: label.to_owned(),
                filtered_rows: payload.number_filtered_rows,
                loaded_rows: payload.number_loaded_rows,
                message,
                error_url: payload.error_url,
            });
        }

        Err(match class {
            LoadErrorClass::Overload => LoadError::Overload {
                label: label.to_owned(),
                status: None,
                message,
            },
            LoadErrorClass::Transient => LoadError::Transient {
                label: label.to_owned(),
                message,
            },
            LoadErrorClass::DataError => LoadError::DataError {
                label: label.to_owned(),
                message,
            },
        })
    }

    pub(super) async fn reconcile_label(
        &self,
        table: &str,
        label: &str,
        expected_rows: u64,
        deadline: Instant,
    ) -> Result<LoadOutcome, LoadError> {
        let mut delay = self.config.in_flight_poll_initial;
        let max_delay = self.config.in_flight_poll_max;

        loop {
            match self.get_load_state_with_deadline(label, deadline).await {
                Ok(state) if state.is_committed() => {
                    return Ok(LoadOutcome::Committed {
                        label: label.to_owned(),
                        loaded_rows: expected_rows,
                        txn_id: None,
                        reconciled: true,
                    });
                }
                Ok(LoadState::Aborted) => {
                    return Err(LoadError::LabelAborted {
                        label: label.to_owned(),
                    });
                }
                Ok(state) if state.is_in_flight() => {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if remaining <= delay {
                        return Err(LoadError::UnresolvedLabel {
                            label: label.to_owned(),
                            table: table.to_owned(),
                            last_state: Some(format!("{state:?}")),
                        });
                    }
                    tokio::time::sleep(delay).await;
                    delay = (delay * 2).min(max_delay);
                }
                Ok(state) => {
                    return Err(LoadError::UnresolvedLabel {
                        label: label.to_owned(),
                        table: table.to_owned(),
                        last_state: Some(format!("{state:?}")),
                    });
                }
                Err(err @ LoadError::Overload { .. }) => return Err(err),
                Err(err) => {
                    return Err(LoadError::UnresolvedLabel {
                        label: label.to_owned(),
                        table: table.to_owned(),
                        last_state: Some(err.to_string()),
                    });
                }
            }
        }
    }
}

pub(super) fn is_redirect(status: u16) -> bool {
    matches!(status, 301 | 302 | 307 | 308)
}

pub(super) fn follow_redirect(
    label: &str,
    current: &ParsedUrl,
    resp: &HttpResponse,
    redirects_left: usize,
) -> Result<ParsedUrl, LoadError> {
    if redirects_left == 0 {
        return Err(LoadError::Transient {
            label: label.to_owned(),
            message: format!("too many redirects (last HTTP {})", resp.status),
        });
    }
    let Some(loc) = resp.headers.get("location").and_then(|v| v.to_str().ok()) else {
        return Err(LoadError::Transient {
            label: label.to_owned(),
            message: format!("redirect {} missing Location header", resp.status),
        });
    };
    current
        .resolve_redirect(loc)
        .map_err(|message| LoadError::Transient {
            label: label.to_owned(),
            message,
        })
}

fn needs_reconcile(status_upper: &str, message: &str) -> bool {
    if matches!(
        status_upper,
        "PUBLISH TIMEOUT" | "PUBLISH_TIMEOUT" | "LABEL ALREADY EXISTS" | "LABEL_ALREADY_EXISTS"
    ) {
        return true;
    }
    let lower = message.to_ascii_lowercase();
    lower.contains("has already been used")
        || lower.contains("label already exists")
        || lower.contains("label_already_exists")
}

pub(super) fn http_status_err(label: &str, status: u16, message: String) -> LoadError {
    match classify_http_status(status) {
        LoadErrorClass::Overload => LoadError::Overload {
            label: label.to_owned(),
            status: Some(status),
            message,
        },
        LoadErrorClass::Transient => LoadError::Transient {
            label: label.to_owned(),
            message: format!("HTTP {status}: {message}"),
        },
        LoadErrorClass::DataError => LoadError::DataError {
            label: label.to_owned(),
            message: format!("HTTP {status}: {message}"),
        },
    }
}

fn conn_err_to_load_err(label: &str, err: ConnError) -> LoadError {
    match err {
        ConnError::InvalidUrl(msg) => LoadError::InvalidUrl(msg),
        ConnError::InvalidHeader(msg) => LoadError::InvalidHeader(msg),
        ConnError::BeforeBodySend(msg) | ConnError::AfterBodySend(msg) => LoadError::Transient {
            label: label.to_owned(),
            message: msg,
        },
    }
}

pub(super) fn retry_delay(attempt: usize) -> Duration {
    let shift = attempt.saturating_sub(1).min(6) as u32;
    Duration::from_millis(50u64.saturating_mul(1u64 << shift))
}

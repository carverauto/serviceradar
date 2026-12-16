use crate::{
    pagination::KeysetDirection,
    parser::{Entity, Filter, OrderClause},
    time::TimeRange,
};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "t", content = "v", rename_all = "snake_case")]
pub enum BindParam {
    Text(String),
    TextArray(Vec<String>),
    IntArray(Vec<i64>),
    Bool(bool),
    Int(i64),
    Float(f64),
    Timestamptz(String),
    Uuid(uuid::Uuid),
    Date(String),
}

impl BindParam {
    pub(crate) fn timestamptz(value: chrono::DateTime<Utc>) -> Self {
        Self::Timestamptz(value.to_rfc3339())
    }

    /// A `date` bind, formatted `YYYY-MM-DD` (ISO 8601), for entities such
    /// as `sweep_coverage` whose time column is a real `date` column rather
    /// than `timestamptz` (issue 4167).
    pub(crate) fn date(value: chrono::NaiveDate) -> Self {
        Self::Date(value.format("%Y-%m-%d").to_string())
    }
}

#[derive(Debug, Clone)]
pub struct QueryPlan {
    pub entity: Entity,
    pub filters: Vec<Filter>,
    pub order: Vec<OrderClause>,
    pub limit: i64,
    pub offset: i64,
    pub time_range: Option<TimeRange>,
    pub stats: Option<crate::parser::StatsSpec>,
    pub downsample: Option<crate::parser::DownsampleSpec>,
    /// Rollup stats type for querying pre-computed CAGGs (e.g., "severity", "summary", "availability")
    pub rollup_stats: Option<String>,
    pub other: bool,
    pub include_deleted: bool,
    /// Maintenance window scans may page past the interactive cursor ceiling.
    /// Set from the `window_scan:true` query token, which is not a column filter.
    pub exhaustive_window: bool,
    /// Set when the effective order is a single declared keyset key: the page
    /// is read by key position and the executor mints the next cursor.
    pub keyset: Option<KeysetPlan>,
}

/// A keyset-paged read: the declared key, its direction, and the last key of
/// the previous page (`None` on the first page, or when a v2 offset cursor
/// positioned this page).
#[derive(Debug, Clone)]
pub struct KeysetPlan {
    pub entity: &'static str,
    pub column: &'static str,
    pub direction: KeysetDirection,
    pub after: Option<String>,
}

impl KeysetPlan {
    pub fn meta(&self) -> KeysetMeta {
        KeysetMeta {
            entity: self.entity.to_string(),
            column: self.column.to_string(),
            direction: self.direction.as_str().to_string(),
        }
    }
}

/// Returned with a keyset-paged translation in place of `next_cursor`: the
/// executor reads `column` from the last row of a full page and asks SRQL to
/// sign the next cursor.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct KeysetMeta {
    pub entity: String,
    pub column: String,
    pub direction: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum QueryDirection {
    #[default]
    Next,
    Prev,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct QueryRequest {
    pub query: String,
    #[serde(default)]
    pub limit: Option<i64>,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub direction: QueryDirection,
    #[serde(default)]
    pub mode: Option<String>,
    /// OTel signals (`logs`, `traces`, `metrics`) the caller may view, as
    /// computed by a trusted caller's access gate. `None` means no trusted set
    /// was supplied.
    ///
    /// Never (de)serialized: the standalone server deserializes this struct
    /// from client JSON, so a wire field here would let any client grant
    /// itself signals. Only in-process callers (the NIF, `EmbeddedSrql`) can
    /// set it, and a query that needs it (`in:otel_services`) fails closed
    /// when it is `None`.
    #[serde(skip)]
    pub permitted_signals: Option<Vec<String>>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct TranslateRequest {
    pub query: String,
    #[serde(default)]
    pub limit: Option<i64>,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default)]
    pub direction: QueryDirection,
    #[serde(default)]
    pub mode: Option<String>,
}

impl From<TranslateRequest> for QueryRequest {
    fn from(request: TranslateRequest) -> Self {
        Self {
            query: request.query,
            limit: request.limit,
            cursor: request.cursor,
            direction: request.direction,
            mode: request.mode,
            permitted_signals: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct PaginationMeta {
    pub next_cursor: Option<String>,
    pub prev_cursor: Option<String>,
    pub limit: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub keyset: Option<KeysetMeta>,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct QueryResponse {
    pub results: Vec<Value>,
    pub pagination: PaginationMeta,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct TranslateResponse {
    /// Executed by a scoped host read adapter, never as SQL.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub read_model: Option<Value>,
    pub sql: String,
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub params: Vec<BindParam>,
    pub pagination: PaginationMeta,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub viz: Option<super::viz::VizMeta>,
}

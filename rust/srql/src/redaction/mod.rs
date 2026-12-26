//! Optional read-time redaction of telemetry rows returned by SRQL.
//!
//! Disabled by default. Embedded hosts that execute translated SQL themselves
//! (the web-ng NIF path) call [`redact_query_rows_json`] on the fetched rows,
//! after pagination cursors have been built from the unredacted rows.

mod keys;
mod policy;
mod text;
mod values;

#[cfg(test)]
mod tests;

use crate::parser::{self, Entity};
use crate::query::QueryResponse;

pub use policy::RedactionPolicy;

/// Default replacement token matching `ServiceRadar.Logging.SecretRedaction.redacted/0`.
pub const DEFAULT_REDACTION_REPLACEMENT: &str = "[REDACTED]";

/// Built-in sensitive key names (and `_`-suffixes) ported from
/// `ServiceRadar.Logging.SecretRedaction`.
pub const BUILTIN_SENSITIVE_KEYS: &[&str] = &[
    "api_key",
    "apikey",
    "authorization",
    "bearer",
    "cookie",
    "credential",
    "credentials",
    "integrity",
    "jwt",
    "nkey",
    "nkey_seed",
    "passphrase",
    "passwd",
    "password",
    "private_key",
    "pwd",
    "secret",
    "secret_key",
    "seed",
    "signing_key",
    "token",
];

/// Applies `policy` to a vector of query results for `entity`.
pub fn redact_query_results(
    policy: &RedactionPolicy,
    entity: &Entity,
    results: &mut [serde_json::Value],
) {
    policy.redact_results_for_entity(entity, results);
}

/// Applies `policy` to a [`QueryResponse`] for `entity`.
pub fn redact_query_response(
    policy: &RedactionPolicy,
    entity: &Entity,
    response: &mut QueryResponse,
) {
    policy.redact_results_for_entity(entity, &mut response.results);
}

/// Redacts a JSON array of result rows for the entity `srql_query` reads.
///
/// `policy_json` is the policy map produced by
/// `ServiceRadar.TelemetryWriter.Settings.redaction_policy/0`. A disabled
/// policy or a non-telemetry entity returns `Ok(None)`: the rows stand as they are.
pub fn redact_query_rows_json(
    srql_query: &str,
    rows_json: &str,
    policy_json: &str,
) -> Result<Option<String>, String> {
    let policy = RedactionPolicy::from_setting_json(Some(policy_json))
        .map_err(|err| format!("invalid redaction policy: {err}"))?;
    if !policy.enabled {
        return Ok(None);
    }
    let entity = parser::parse(srql_query)
        .map_err(|err| format!("invalid SRQL query for redaction: {err}"))?
        .entity;
    if !is_telemetry_entity(&entity) {
        return Ok(None);
    }
    let mut rows: Vec<serde_json::Value> = serde_json::from_str(rows_json)
        .map_err(|err| format!("invalid result rows for redaction: {err}"))?;
    policy.redact_results_for_entity(&entity, &mut rows);
    serde_json::to_string(&rows)
        .map(Some)
        .map_err(|err| format!("failed to encode redacted rows: {err}"))
}

/// Returns `true` for telemetry entities governed by the optional read-time redaction policy.
pub fn is_telemetry_entity(entity: &Entity) -> bool {
    matches!(
        entity,
        Entity::Logs
            | Entity::Events
            | Entity::SecurityEvents
            | Entity::SecurityFindings
            | Entity::ScanActivity
            | Entity::DnsActivity
            | Entity::BmpEvents
            | Entity::Traces
            | Entity::TraceSummaries
            | Entity::OtelMetrics
            | Entity::OtelMetricPoints
            | Entity::TimeseriesMetrics
            | Entity::TimeseriesMetricInterfaceHourly
            | Entity::TimeseriesMetricDiskHourly
            | Entity::SnmpMetrics
            | Entity::NetperfMetrics
            | Entity::CpuMetrics
            | Entity::MemoryMetrics
            | Entity::DiskMetrics
            | Entity::ProcessMetrics
            | Entity::Flows
            | Entity::AttributedFlows
            | Entity::RumBeacons
            | Entity::MtrHops
            | Entity::MtrTraces
            | Entity::CompositeResults
            | Entity::DeclarativeCheckResults
            | Entity::HorizonOutages
            | Entity::HorizonBgp
            | Entity::HorizonZombies
            | Entity::HorizonPaths
            | Entity::HorizonIspAccountability
            | Entity::AnomalyEpisodes
            | Entity::AnomalyTransitions
            | Entity::ThreatIntelMatches
    )
}

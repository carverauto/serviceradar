//! gRPC identity of a span, across OpenTelemetry RPC semantic convention versions.
//!
//! | | semconv 1.45 (otelgrpc 0.73) | earlier |
//! | --- | --- | --- |
//! | service | first part of `rpc.method` | `rpc.service` |
//! | method | `rpc.method` = `package.Service/Method` | `rpc.method` = `Method` |
//! | status | `rpc.status_code`, canonical name | `rpc.grpc.status_code`, number |

use std::collections::HashMap;

/// Canonical names from the gRPC status code registry, indexed by code.
const STATUS_NAMES: [&str; 17] = [
    "OK",
    "CANCELLED",
    "UNKNOWN",
    "INVALID_ARGUMENT",
    "DEADLINE_EXCEEDED",
    "NOT_FOUND",
    "ALREADY_EXISTS",
    "PERMISSION_DENIED",
    "RESOURCE_EXHAUSTED",
    "FAILED_PRECONDITION",
    "ABORTED",
    "OUT_OF_RANGE",
    "UNIMPLEMENTED",
    "INTERNAL",
    "UNAVAILABLE",
    "DATA_LOSS",
    "UNAUTHENTICATED",
];

pub(crate) struct GrpcCall<'a> {
    pub(crate) service: &'a str,
    pub(crate) method: &'a str,
    /// Canonical status name; the value as sent when it is not a known code.
    pub(crate) status: Option<&'a str>,
}

/// The gRPC call a span describes, or `None` when it has no `rpc.method` or names an RPC
/// system other than gRPC.
pub(crate) fn grpc_call<'a>(attributes: &HashMap<&str, &'a str>) -> Option<GrpcCall<'a>> {
    let system = attributes
        .get("rpc.system.name")
        .or_else(|| attributes.get("rpc.system"));
    if system.is_some_and(|system| *system != "grpc") {
        return None;
    }
    let method = *attributes.get("rpc.method")?;
    let (service, method) = match attributes.get("rpc.service") {
        Some(service) => (*service, method),
        None => method.rsplit_once('/').unwrap_or(("unknown", method)),
    };
    let status = attributes
        .get("rpc.status_code")
        .or_else(|| attributes.get("rpc.grpc.status_code"))
        .copied()
        .map(status_name);
    Some(GrpcCall {
        service,
        method,
        status,
    })
}

fn status_name(status: &str) -> &str {
    status
        .parse::<usize>()
        .ok()
        .and_then(|code| STATUS_NAMES.get(code).copied())
        .unwrap_or(status)
}

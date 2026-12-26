#[cfg(panic = "abort")]
compile_error!("srql_nif requires panic=unwind to contain native panics");

use capnp::message::{Builder, ReaderOptions};
use capnp::serialize;
use chrono::{TimeZone, Utc};
use rustler::{Binary, Encoder, Env, OwnedBinary, Term};
use serde_json::{Map, Value};
use std::io::Cursor;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::str::FromStr;

mod arrow_rows;

mod atoms {
    rustler::atoms! {
        ok,
        error
    }
}

mod update_capnp {
    include!(concat!(env!("OUT_DIR"), "/update_capnp.rs"));
}

/// Parse an SRQL query and return the AST as JSON.
/// This allows Elixir to consume the structured query without re-parsing.
#[rustler::nif(schedule = "DirtyCpu")]
fn parse_ast(env: Env, srql_query: String) -> Term {
    match srql::parser::parse(&srql_query) {
        Ok(ast) => match serde_json::to_string(&ast) {
            Ok(json) => (atoms::ok(), json).encode(env),
            Err(err) => (atoms::error(), format!("failed to encode SRQL AST: {err}")).encode(env),
        },
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

/// Compile options from the caller's own definitions, never from the query
/// string. Decoded from an Elixir map with exactly these atom keys.
///
/// `permitted_signals` is the caller's trusted set of viewable OTel signals
/// (`logs`, `traces`, `metrics`), computed by its access gate. `nil` means no
/// set was supplied, and queries that need one (`in:otel_services`) fail
/// closed; a permission failure comes back as `{:error, "forbidden: ..."}`.
///
/// `trace_summary_horizon_seconds` is the trace summary writer's late-span
/// horizon and `trace_layout` the warehouse's trace layout (`legacy` or
/// `partitioned`), both from core. StarRocks trace summary queries are refused
/// without the horizon, and a horizon without a layout, or with an unknown
/// one, is refused.
///
/// `camera_scope` is the caller's trusted camera scope, `:all` or
/// `{:device_groups, ids}`. `nil` means none was supplied, and
/// `in:camera_sources` fails closed.
#[derive(rustler::NifMap)]
struct TranslateOptions {
    permitted_signals: Option<Vec<String>>,
    trace_summary_horizon_seconds: Option<i64>,
    trace_layout: Option<String>,
    camera_scope: Option<CameraScope>,
}

#[derive(rustler::NifTaggedEnum)]
enum CameraScope {
    All,
    DeviceGroups(Vec<String>),
}

impl From<CameraScope> for srql::config::CameraScope {
    fn from(scope: CameraScope) -> Self {
        match scope {
            CameraScope::All => Self::All,
            CameraScope::DeviceGroups(ids) => Self::DeviceGroups(ids),
        }
    }
}

fn trace_summary_read(
    options: &TranslateOptions,
) -> Result<Option<srql::config::TraceSummaryRead>, String> {
    let Some(horizon_seconds) = options.trace_summary_horizon_seconds else {
        return Ok(None);
    };
    let name = options
        .trace_layout
        .as_deref()
        .ok_or_else(|| "trace summary horizon without a trace layout".to_string())?;
    let layout = srql::config::TraceLayout::parse(name)
        .ok_or_else(|| format!("unknown trace layout {name:?}"))?;
    Ok(Some(srql::config::TraceSummaryRead {
        horizon_seconds,
        layout,
    }))
}

/// Translate an SRQL query to SQL. `ServiceRadarSRQL.Native.translate/5..7`
/// build `options` and call this.
#[rustler::nif(schedule = "DirtyCpu")]
fn translate_with_options(
    env: Env,
    srql_query: String,
    limit: Option<i64>,
    cursor: Option<String>,
    direction: Option<String>,
    mode: Option<String>,
    options: TranslateOptions,
) -> Term {
    let direction = match direction.as_deref() {
        Some("prev") => srql::QueryDirection::Prev,
        _ => srql::QueryDirection::Next,
    };

    let trace_summary_read = match trace_summary_read(&options) {
        Ok(read) => read,
        Err(err) => return (atoms::error(), err).encode(env),
    };

    let request = srql::QueryRequest {
        query: srql_query,
        limit,
        cursor,
        direction,
        mode,
        permitted_signals: options.permitted_signals,
    };

    let mut config = srql::config::AppConfig::embedded("postgres://unused/db".to_string());
    config.trace_summary_read = trace_summary_read;
    config.camera_scope = options.camera_scope.map(Into::into);

    let response = match srql::query::translate_request(&config, request) {
        Ok(response) => response,
        Err(err) => return (atoms::error(), err.to_string()).encode(env),
    };

    match serde_json::to_string(&response) {
        Ok(json) => (atoms::ok(), json).encode(env),
        Err(err) => (
            atoms::error(),
            format!("failed to encode SRQL translation: {err}"),
        )
            .encode(env),
    }
}

/// Sign the next keyset (v3) cursor for a keyset-paged translation.
///
/// A translation whose order is a declared keyset key returns
/// `pagination.keyset = {entity, column, direction}` instead of a cursor. The
/// executor that ran the page reads `column` from the last row of a full page
/// and calls this; the signing secret never leaves the NIF.
#[rustler::nif]
fn keyset_cursor(env: Env, entity: String, column: String, direction: String, key: String) -> Term {
    let config = srql::config::AppConfig::embedded("postgres://unused/db".to_string());
    let minted = srql::pagination::KeysetDirection::parse(&direction).and_then(|direction| {
        srql::pagination::encode_keyset_cursor(
            &entity,
            &column,
            direction,
            &key,
            &config.cursor_secret,
        )
    });
    match minted {
        Ok(cursor) => (atoms::ok(), cursor).encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

/// Compile exact interface pairs without expanding them to a device/index cross
/// product. The owner enforces the complete request budget before JSON decode.
#[rustler::nif(schedule = "DirtyCpu")]
fn translate_interface_rates<'a>(
    env: Env<'a>,
    request: Binary<'a>,
    mode: Option<String>,
) -> Term<'a> {
    use srql::query::interface_rates::{
        translate_interface_rates, InterfaceRateRequest, MAX_REQUEST_BYTES,
    };
    if request.len() > MAX_REQUEST_BYTES {
        return (atoms::error(), "interface-rate request exceeds byte budget").encode(env);
    }
    let request: InterfaceRateRequest = match serde_json::from_slice(request.as_slice()) {
        Ok(request) => request,
        Err(_) => return (atoms::error(), "invalid interface-rate request").encode(env),
    };
    let config = srql::config::AppConfig::embedded("postgres://unused/db".to_string());
    match translate_interface_rates(&config, request, mode.as_deref()) {
        Ok(response) => match serde_json::to_string(&response) {
            Ok(json) => (atoms::ok(), json).encode(env),
            Err(_) => (
                atoms::error(),
                "failed to encode interface-rate translation",
            )
                .encode(env),
        },
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

/// Apply the read-time redaction policy to JSON result rows of `srql_query`.
/// Returns `{:ok, nil}` when the rows stand unchanged: a non-telemetry entity
/// or a disabled policy.
#[rustler::nif(schedule = "DirtyCpu")]
fn redact_rows(env: Env, srql_query: String, rows_json: String, policy_json: String) -> Term {
    match srql::redact_query_rows_json(&srql_query, &rows_json, &policy_json) {
        Ok(json) => (atoms::ok(), json).encode(env),
        Err(err) => (atoms::error(), err).encode(env),
    }
}

/// `float64_columns` are always written as Float64; the type of every other
/// column follows from its values.
#[rustler::nif(schedule = "DirtyCpu")]
fn encode_arrow_json(
    env: Env,
    columns: Vec<String>,
    rows_json: String,
    float64_columns: Vec<String>,
) -> Term {
    match arrow_rows::encode(&columns, &float64_columns, &rows_json) {
        Ok(bytes) => {
            let mut out = match OwnedBinary::new(bytes.len()) {
                Some(buf) => buf,
                None => return (atoms::error(), "failed to allocate Arrow payload").encode(env),
            };
            out.as_mut_slice().copy_from_slice(&bytes);
            (atoms::ok(), out.release(env)).encode(env)
        }
        Err(err) => (atoms::error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn decode_arancini_update_capnp<'a>(env: Env<'a>, payload: Binary<'a>) -> Term<'a> {
    match decode_capnp_payload(payload.as_slice()) {
        Ok(value) => match serde_json::to_string(&value) {
            Ok(json) => (atoms::ok(), json).encode(env),
            Err(err) => (
                atoms::error(),
                format!("failed to encode decoded Cap'n Proto payload: {err}"),
            )
                .encode(env),
        },
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_arancini_update_capnp(env: Env, json_payload: String) -> Term {
    let value: Value = match serde_json::from_str(&json_payload) {
        Ok(v) => v,
        Err(err) => {
            return (
                atoms::error(),
                format!("failed to parse JSON payload for Cap'n Proto encoding: {err}"),
            )
                .encode(env);
        }
    };

    match encode_capnp_payload(&value) {
        Ok(bytes) => {
            let mut out = match OwnedBinary::new(bytes.len()) {
                Some(buf) => buf,
                None => return (atoms::error(), "failed to allocate output binary").encode(env),
            };
            out.as_mut_slice().copy_from_slice(&bytes);
            (atoms::ok(), out.release(env)).encode(env)
        }
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

fn decode_capnp_payload(bytes: &[u8]) -> anyhow::Result<Value> {
    let mut cursor = Cursor::new(bytes);
    let reader = serialize::read_message(&mut cursor, ReaderOptions::new())
        .map_err(|err| anyhow::anyhow!("failed to read Cap'n Proto message: {err}"))?;
    let update = reader
        .get_root::<update_capnp::update::Reader>()
        .map_err(|err| anyhow::anyhow!("failed to read Cap'n Proto update root: {err}"))?;

    let router_addr = decode_ip(update.get_router_addr().unwrap_or_default())
        .map(|ip| ip.to_string())
        .ok_or_else(|| anyhow::anyhow!("missing or invalid routerAddr"))?;
    let peer_addr = decode_ip(update.get_peer_addr().unwrap_or_default())
        .map(|ip| ip.to_string())
        .ok_or_else(|| anyhow::anyhow!("missing or invalid peerAddr"))?;
    let prefix_addr = decode_ip(update.get_prefix_addr().unwrap_or_default())
        .map(|ip| ip.to_string())
        .ok_or_else(|| anyhow::anyhow!("missing or invalid prefixAddr"))?;

    let mut payload = Map::new();
    payload.insert(
        "time_received_ns".to_string(),
        Value::String(nanos_to_iso8601(update.get_time_received_ns())),
    );
    payload.insert(
        "time_bmp_header_ns".to_string(),
        Value::String(nanos_to_iso8601(update.get_time_bmp_header_ns())),
    );
    payload.insert("router_addr".to_string(), Value::String(router_addr));
    payload.insert("peer_addr".to_string(), Value::String(peer_addr));
    payload.insert(
        "peer_asn".to_string(),
        Value::Number(serde_json::Number::from(update.get_peer_asn() as u64)),
    );
    payload.insert("prefix_addr".to_string(), Value::String(prefix_addr));
    payload.insert(
        "prefix_len".to_string(),
        Value::Number(serde_json::Number::from(update.get_prefix_len() as u64)),
    );
    payload.insert("announced".to_string(), Value::Bool(update.get_announced()));
    payload.insert("synthetic".to_string(), Value::Bool(update.get_synthetic()));

    Ok(Value::Object(payload))
}

fn encode_capnp_payload(value: &Value) -> anyhow::Result<Vec<u8>> {
    let obj = value
        .as_object()
        .ok_or_else(|| anyhow::anyhow!("payload must be a JSON object"))?;

    let router_addr = required_ip_bytes(obj, "router_addr")?;
    let peer_addr = required_ip_bytes(obj, "peer_addr")?;
    let prefix_addr = required_ip_bytes(obj, "prefix_addr")?;

    let peer_asn = required_u64(obj, "peer_asn")? as u32;
    let prefix_len = required_u64(obj, "prefix_len")? as u8;
    let announced = required_bool(obj, "announced")?;
    let synthetic = optional_bool(obj, "synthetic").unwrap_or(false);

    let time_received_ns = optional_u64(obj, "time_received_ns")
        .or_else(|| optional_iso8601_to_nanos(obj, "time_received_ns"))
        .unwrap_or_else(now_nanos);
    let time_bmp_header_ns = optional_u64(obj, "time_bmp_header_ns")
        .or_else(|| optional_iso8601_to_nanos(obj, "time_bmp_header_ns"))
        .unwrap_or(time_received_ns);

    let mut message = Builder::new_default();
    {
        let mut u = message.init_root::<update_capnp::update::Builder>();
        u.set_time_received_ns(time_received_ns);
        u.set_time_bmp_header_ns(time_bmp_header_ns);
        u.set_router_addr(&router_addr);
        u.set_router_port(0);
        u.set_peer_addr(&peer_addr);
        u.set_peer_bgp_id(0);
        u.set_peer_asn(peer_asn);
        u.set_prefix_addr(&prefix_addr);
        u.set_prefix_len(prefix_len);
        u.set_is_post_policy(false);
        u.set_is_adj_rib_out(false);
        u.set_announced(announced);
        u.set_synthetic(synthetic);
    }

    let mut out = Vec::with_capacity(256);
    serialize::write_message(&mut out, &message)
        .map_err(|err| anyhow::anyhow!("failed to write Cap'n Proto message: {err}"))?;
    Ok(out)
}

fn decode_ip(bytes: &[u8]) -> Option<IpAddr> {
    match bytes.len() {
        4 => Some(IpAddr::V4(Ipv4Addr::new(
            bytes[0], bytes[1], bytes[2], bytes[3],
        ))),
        16 => {
            let mut octets = [0u8; 16];
            octets.copy_from_slice(bytes);
            let v6 = Ipv6Addr::from(octets);
            Some(
                v6.to_ipv4_mapped()
                    .map(IpAddr::V4)
                    .unwrap_or(IpAddr::V6(v6)),
            )
        }
        _ => None,
    }
}

fn ip_to_wire_bytes(ip: IpAddr) -> [u8; 16] {
    match ip {
        IpAddr::V4(v4) => v4.to_ipv6_mapped().octets(),
        IpAddr::V6(v6) => v6.octets(),
    }
}

fn required_ip_bytes(obj: &Map<String, Value>, key: &str) -> anyhow::Result<[u8; 16]> {
    let value = required_string(obj, key)?;
    let ip =
        IpAddr::from_str(value).map_err(|err| anyhow::anyhow!("invalid IP for {key}: {err}"))?;
    Ok(ip_to_wire_bytes(ip))
}

fn required_string<'a>(obj: &'a Map<String, Value>, key: &str) -> anyhow::Result<&'a str> {
    obj.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("missing required string field {key}"))
}

fn required_u64(obj: &Map<String, Value>, key: &str) -> anyhow::Result<u64> {
    obj.get(key)
        .and_then(Value::as_u64)
        .ok_or_else(|| anyhow::anyhow!("missing required numeric field {key}"))
}

fn required_bool(obj: &Map<String, Value>, key: &str) -> anyhow::Result<bool> {
    obj.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| anyhow::anyhow!("missing required boolean field {key}"))
}

fn optional_u64(obj: &Map<String, Value>, key: &str) -> Option<u64> {
    obj.get(key).and_then(Value::as_u64)
}

fn optional_bool(obj: &Map<String, Value>, key: &str) -> Option<bool> {
    obj.get(key).and_then(Value::as_bool)
}

fn optional_iso8601_to_nanos(obj: &Map<String, Value>, key: &str) -> Option<u64> {
    obj.get(key).and_then(Value::as_str).and_then(|value| {
        chrono::DateTime::parse_from_rfc3339(value)
            .ok()
            .map(|dt| dt.with_timezone(&Utc).timestamp_nanos_opt())
            .and_then(|n| n)
            .map(|n| n as u64)
    })
}

fn nanos_to_iso8601(ns: u64) -> String {
    let secs = (ns / 1_000_000_000) as i64;
    let nanos = (ns % 1_000_000_000) as u32;
    Utc.timestamp_opt(secs, nanos)
        .single()
        .map(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Nanos, true))
        .unwrap_or_else(|| "1970-01-01T00:00:00Z".to_string())
}

fn now_nanos() -> u64 {
    Utc::now()
        .timestamp_nanos_opt()
        .map(|n| n as u64)
        .unwrap_or(0)
}

rustler::init!("Elixir.ServiceRadarSRQL.Native");

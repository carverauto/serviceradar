#[cfg(panic = "abort")]
compile_error!("srql_nif requires panic=unwind to contain native panics");

use rustler::{Binary, Encoder, Env, OwnedBinary, Term};

mod arrow_rows;

mod atoms {
    rustler::atoms! {
        ok,
        error
    }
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

rustler::init!("Elixir.ServiceRadarSRQL.Native");

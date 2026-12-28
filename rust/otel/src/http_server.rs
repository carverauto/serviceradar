//! OTLP/HTTP listener (default port 4318).
//!
//! Serves the standard OTLP/HTTP endpoints:
//!   POST /v1/traces, POST /v1/logs, POST /v1/metrics
//!
//! Supported request encoding: binary protobuf (`application/x-protobuf`),
//! optionally gzip Content-Encoding. OTLP/JSON is intentionally NOT
//! supported (prost has no canonical protobuf-JSON transcoding); JSON
//! requests receive 415 with a message pointing at protobuf or gRPC.
//!
//! Responses are protobuf-encoded `Export*ServiceResponse` messages with
//! OTLP partial_success semantics. CORS is permissive by default
//! (`allowed_origins = ["*"]`) so browser-based exporters work out of the
//! box; restrict it for public deployments.

use std::convert::Infallible;
use std::io::Read;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use http_body_util::{BodyExt, Full, Limited};
use hyper::body::{Bytes, Incoming};
use hyper::header::{self, HeaderMap, HeaderValue};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use hyper_util::server::conn::auto::Builder as ConnBuilder;
use log::{debug, info};
use prost::Message;
use tokio::net::TcpListener;
use tokio::sync::Semaphore;
use tokio::time::timeout;

use crate::ServiceRadarCollector;
use crate::auth::IngestAuth;
use crate::config::Config;
use crate::opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use crate::opentelemetry::proto::collector::metrics::v1::ExportMetricsServiceRequest;
use crate::opentelemetry::proto::collector::trace::v1::ExportTraceServiceRequest;
use crate::output::IngestContext;

const CONTENT_TYPE_PROTOBUF: &str = "application/x-protobuf";
const MAX_HTTP_CONNECTIONS: usize = 64;
const MAX_HTTP2_STREAMS: u32 = 8;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_CONNECTION_AGE: Duration = Duration::from_secs(300);
// Allow for compressed bytes, expanded bytes and decoded data. Admission is
// shared by every connection/HTTP2 stream, including anonymous deployments.
const REQUEST_MEMORY_BUDGET: usize = 128 * 1024 * 1024;
const RUM_REQUEST_CONCURRENCY: usize = 64;

fn request_concurrency(max_request_bytes: usize) -> usize {
    (REQUEST_MEMORY_BUDGET / max_request_bytes.saturating_mul(3).max(1)).clamp(1, 16)
}

type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// Server TLS identity (PEM-encoded) reused from the gRPC listener so the
/// OTLP/HTTP endpoint presents the same certificate.
#[derive(Clone)]
pub struct TlsIdentityPem {
    pub cert_pem: Vec<u8>,
    pub key_pem: Vec<u8>,
}

#[derive(Clone)]
pub struct HttpServerOptions {
    pub addr: SocketAddr,
    pub allowed_origins: Vec<String>,
    pub max_request_bytes: usize,
    pub tls_identity: Option<TlsIdentityPem>,
    /// Ingestion-token authentication shared with the gRPC listener
    /// (`[auth]`); [`IngestAuth::disabled`] when enforcement is off.
    pub auth: Arc<IngestAuth>,
    /// Public Boomerang RUM ingestion runtime (`/rum/v1/beacon`).
    pub rum: Arc<crate::rum::RumRuntime>,
}

impl HttpServerOptions {
    /// Builds listener options from the collector config. Returns `None`
    /// when the HTTP listener is disabled. The gRPC TLS server certificate
    /// is reused when configured and `server.http.tls_enabled` is true
    /// (the default); otherwise the listener is plaintext. Disabling
    /// `tls_enabled` supports running behind a TLS-terminating gateway.
    pub fn from_config(config: &Config) -> Result<Option<Self>, BoxError> {
        if !config.server.http.enabled {
            return Ok(None);
        }

        let addr = config
            .http_address()
            .parse()
            .map_err(|e| format!("invalid OTLP/HTTP bind address: {e}"))?;

        let tls_identity = if !config.server.http.tls_enabled {
            None
        } else {
            match &config.grpc_tls {
                Some(tls) => Some(TlsIdentityPem {
                    cert_pem: std::fs::read(&tls.cert_file).map_err(|e| {
                        format!(
                            "failed to read TLS certificate '{}' for OTLP/HTTP listener: {e}",
                            tls.cert_file
                        )
                    })?,
                    key_pem: std::fs::read(&tls.key_file).map_err(|e| {
                        format!(
                            "failed to read TLS key '{}' for OTLP/HTTP listener: {e}",
                            tls.key_file
                        )
                    })?,
                }),
                None => None,
            }
        };

        let auth = IngestAuth::from_config(&config.auth)
            .map_err(|e| format!("invalid [auth] configuration: {e}"))?;

        let rum = Arc::new(crate::rum::RumRuntime::new(
            config.rum.clone(),
            Arc::new(crate::rum::policy::RumPolicyCache::default()),
        ));

        Ok(Some(Self {
            addr,
            allowed_origins: config.server.http.allowed_origins.clone(),
            max_request_bytes: config.server.max_request_bytes,
            tls_identity,
            auth: Arc::new(auth),
            rum,
        }))
    }
}

/// Starts the OTLP/HTTP listener. Runs until the process exits.
pub async fn start_http_server(
    options: HttpServerOptions,
    collector: ServiceRadarCollector,
) -> Result<(), BoxError> {
    let listener = TcpListener::bind(options.addr).await?;
    let tls_acceptor = match &options.tls_identity {
        Some(identity) => Some(build_tls_acceptor(identity)?),
        None => None,
    };

    info!(
        "OTLP/HTTP listener on {} (tls: {}, max request size: {} bytes)",
        options.addr,
        tls_acceptor.is_some(),
        options.max_request_bytes
    );

    let connections = Arc::new(Semaphore::new(MAX_HTTP_CONNECTIONS));
    let requests = Arc::new(Semaphore::new(request_concurrency(
        options.max_request_bytes,
    )));
    let rum_requests = Arc::new(Semaphore::new(RUM_REQUEST_CONCURRENCY));
    let shared = Arc::new((options, collector));

    loop {
        let (stream, peer) = listener.accept().await?;
        let Ok(connection_permit) = Arc::clone(&connections).try_acquire_owned() else {
            drop(stream);
            continue;
        };
        let requests = Arc::clone(&requests);
        let rum_requests = Arc::clone(&rum_requests);
        let shared = Arc::clone(&shared);
        let tls_acceptor = tls_acceptor.clone();

        tokio::spawn(async move {
            let _connection_permit = connection_permit;
            let peer_ip = peer.ip();
            let service = service_fn(move |req: Request<Incoming>| {
                let shared = Arc::clone(&shared);
                let requests = Arc::clone(&requests);
                let rum_requests = Arc::clone(&rum_requests);
                async move {
                    let (options, collector) = &*shared;
                    let limits = RequestLimits {
                        otlp: &requests,
                        rum: &rum_requests,
                    };
                    Ok::<_, Infallible>(
                        handle_request(req, options, collector, limits, Some(peer_ip)).await,
                    )
                }
            });

            let mut builder = ConnBuilder::new(hyper_util::rt::TokioExecutor::new());
            builder
                .http1()
                .timer(TokioTimer::new())
                .header_read_timeout(HANDSHAKE_TIMEOUT);
            builder.http2().max_concurrent_streams(MAX_HTTP2_STREAMS);
            let connection = async {
                match tls_acceptor {
                    Some(acceptor) => {
                        match timeout(HANDSHAKE_TIMEOUT, acceptor.accept(stream)).await {
                            Ok(Ok(tls_stream)) => {
                                builder
                                    .serve_connection(TokioIo::new(tls_stream), service)
                                    .await
                            }
                            result => {
                                let _ = result;
                                debug!("OTLP/HTTP TLS handshake from {peer} failed or timed out");
                                Ok(())
                            }
                        }
                    }
                    None => {
                        builder
                            .serve_connection(TokioIo::new(stream), service)
                            .await
                    }
                }
            };
            // Also bounds peers stalled before auto-protocol detection or on
            // HTTP2 headers, where HTTP1's header timer does not apply.
            match timeout(MAX_CONNECTION_AGE, connection).await {
                Ok(Err(e)) => debug!("OTLP/HTTP connection from {peer} ended with error: {e:?}"),
                Err(_) => debug!("OTLP/HTTP connection from {peer} reached maximum age"),
                Ok(Ok(())) => {}
            }
        });
    }
}

fn build_tls_acceptor(identity: &TlsIdentityPem) -> Result<tokio_rustls::TlsAcceptor, BoxError> {
    let certs = rustls_pemfile::certs(&mut identity.cert_pem.as_slice())
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("failed to parse TLS certificate for OTLP/HTTP listener: {e}"))?;
    if certs.is_empty() {
        return Err("no certificates found in TLS cert file for OTLP/HTTP listener".into());
    }
    let key = rustls_pemfile::private_key(&mut identity.key_pem.as_slice())
        .map_err(|e| format!("failed to parse TLS key for OTLP/HTTP listener: {e}"))?
        .ok_or("no private key found in TLS key file for OTLP/HTTP listener")?;

    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut config = rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("failed to select TLS protocol versions for OTLP/HTTP listener: {e}"))?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("invalid TLS identity for OTLP/HTTP listener: {e}"))?;
    config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];

    Ok(tokio_rustls::TlsAcceptor::from(Arc::new(config)))
}

#[derive(Clone, Copy)]
struct RequestLimits<'a> {
    otlp: &'a Semaphore,
    rum: &'a Semaphore,
}

async fn handle_request<B>(
    req: Request<B>,
    options: &HttpServerOptions,
    collector: &ServiceRadarCollector,
    limits: RequestLimits<'_>,
    peer_ip: Option<IpAddr>,
) -> Response<Full<Bytes>>
where
    B: hyper::body::Body<Data = Bytes> + Send,
    B::Error: std::error::Error + Send + Sync + 'static,
{
    let (parts, body) = req.into_parts();
    if parts.uri.path() == crate::rum::RUM_BEACON_PATH {
        let Ok(_permit) = limits.rum.try_acquire() else {
            return retryable_error_response("RUM request capacity exhausted".to_owned(), None);
        };
        let query = parts.uri.query().map(str::to_owned);
        let operation = crate::rum::handle_rum_request(
            &parts.method,
            query.as_deref(),
            &parts.headers,
            body,
            peer_ip,
            &options.rum,
            collector,
        );
        return match timeout(REQUEST_TIMEOUT, operation).await {
            Ok(response) => response,
            Err(_) => error_response(
                StatusCode::REQUEST_TIMEOUT,
                "request timed out while reading body".to_owned(),
                None,
            ),
        };
    }

    let origin = parts
        .headers
        .get(header::ORIGIN)
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);
    let cors_origin = resolve_cors_origin(&options.allowed_origins, origin.as_deref());

    if let Err(response) = admit_request(
        &parts.method,
        parts.uri.path(),
        &parts.headers,
        options,
        cors_origin.clone(),
    ) {
        return *response;
    }
    let Ok(_permit) = limits.otlp.try_acquire() else {
        return retryable_error_response(
            "OTLP/HTTP request capacity exhausted".to_owned(),
            cors_origin,
        );
    };

    let operation = async {
        let body = match Limited::new(body, options.max_request_bytes)
            .collect()
            .await
        {
            Ok(collected) => collected.to_bytes(),
            Err(e) => {
                return if e
                    .downcast_ref::<http_body_util::LengthLimitError>()
                    .is_some()
                {
                    error_response(
                        StatusCode::PAYLOAD_TOO_LARGE,
                        format!(
                            "request body exceeds max_request_bytes ({})",
                            options.max_request_bytes
                        ),
                        cors_origin.clone(),
                    )
                } else {
                    error_response(
                        StatusCode::BAD_REQUEST,
                        "failed to read request body".to_owned(),
                        cors_origin.clone(),
                    )
                };
            }
        };
        handle_otlp(
            &parts.method,
            parts.uri.path(),
            &parts.headers,
            body,
            options,
            collector,
            cors_origin.clone(),
        )
        .await
    };
    match timeout(REQUEST_TIMEOUT, operation).await {
        Ok(response) => response,
        Err(_) => error_response(
            StatusCode::REQUEST_TIMEOUT,
            "OTLP/HTTP request timed out".to_owned(),
            cors_origin,
        ),
    }
}

fn admit_request(
    method: &Method,
    path: &str,
    headers: &HeaderMap,
    options: &HttpServerOptions,
    cors_origin: Option<String>,
) -> Result<IngestContext, Box<Response<Full<Bytes>>>> {
    // CORS preflight stays unauthenticated so browser SDKs can negotiate
    // before sending credentialed exports.
    if method == Method::OPTIONS {
        return Err(Box::new(preflight_response(cors_origin)));
    }

    // Ingestion authentication (no-op when [auth] enforcement is off; a
    // matching token still resolves the sender identity for attribution).
    let credential = crate::auth::credential_from_http_headers(headers);
    let ctx = match options.auth.authenticate(credential.as_deref()) {
        Ok(identity) => IngestContext { identity },
        Err(e) => {
            return Err(Box::new(error_response(
                StatusCode::UNAUTHORIZED,
                e.message().to_string(),
                cors_origin,
            )));
        }
    };

    if method != Method::POST {
        return Err(Box::new(error_response(
            StatusCode::METHOD_NOT_ALLOWED,
            "only POST is supported on OTLP/HTTP endpoints".to_string(),
            cors_origin,
        )));
    }

    if !matches!(path, "/v1/traces" | "/v1/logs" | "/v1/metrics") {
        return Err(Box::new(error_response(
            StatusCode::NOT_FOUND,
            "unknown path; OTLP/HTTP endpoints are /v1/traces, /v1/logs, /v1/metrics".to_string(),
            cors_origin,
        )));
    }

    // Content-Type: binary protobuf only. OTLP/JSON would require canonical
    // protobuf-JSON transcoding that prost does not provide.
    let content_type = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    match content_type.as_str() {
        CONTENT_TYPE_PROTOBUF | "application/protobuf" => {}
        "application/json" => {
            return Err(Box::new(error_response(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                "OTLP/JSON is not supported; send binary OTLP protobuf (Content-Type: \
                 application/x-protobuf) or use OTLP/gRPC on the gRPC port"
                    .to_string(),
                cors_origin,
            )));
        }
        other => {
            return Err(Box::new(error_response(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                format!("unsupported content-type '{other}'; expected application/x-protobuf"),
                cors_origin,
            )));
        }
    }

    // Content-Encoding: identity or gzip (the OTel SDK/Collector default).
    let content_encoding = headers
        .get(header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if !matches!(content_encoding.as_str(), "" | "identity" | "gzip") {
        return Err(Box::new(error_response(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            format!("unsupported content-encoding '{content_encoding}'; use gzip or identity"),
            cors_origin,
        )));
    }
    Ok(ctx)
}

/// Transport-independent OTLP/HTTP request handler (body already collected),
/// kept separate from hyper plumbing so it is directly unit-testable.
async fn handle_otlp(
    method: &Method,
    path: &str,
    headers: &HeaderMap,
    body: Bytes,
    options: &HttpServerOptions,
    collector: &ServiceRadarCollector,
    cors_origin: Option<String>,
) -> Response<Full<Bytes>> {
    // Repeat admission after collection for the transport-independent path.
    let ctx = match admit_request(method, path, headers, options, cors_origin.clone()) {
        Ok(ctx) => ctx,
        Err(response) => return *response,
    };
    let content_encoding = headers
        .get(header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let body = match content_encoding.as_str() {
        "" | "identity" => body,
        "gzip" => match gunzip(&body, options.max_request_bytes) {
            Ok(decompressed) => decompressed,
            Err(GunzipError::TooLarge) => {
                return error_response(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    format!(
                        "decompressed request body exceeds max_request_bytes ({})",
                        options.max_request_bytes
                    ),
                    cors_origin,
                );
            }
            Err(GunzipError::Invalid) => {
                return error_response(
                    StatusCode::BAD_REQUEST,
                    "invalid gzip request body".to_string(),
                    cors_origin,
                );
            }
        },
        other => {
            return error_response(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                format!("unsupported content-encoding '{other}'; use gzip or identity"),
                cors_origin,
            );
        }
    };

    match path {
        "/v1/traces" => {
            let request = match ExportTraceServiceRequest::decode(body) {
                Ok(request) => request,
                Err(e) => return decode_error_response(e, cors_origin),
            };
            match collector.handle_traces(request, &ctx).await {
                Ok(response) => protobuf_response(response.encode_to_vec(), cors_origin),
                Err(e) => retryable_error_response(e.message, cors_origin),
            }
        }
        "/v1/logs" => {
            let request = match ExportLogsServiceRequest::decode(body) {
                Ok(request) => request,
                Err(e) => return decode_error_response(e, cors_origin),
            };
            match collector.handle_logs(request, &ctx).await {
                Ok(response) => protobuf_response(response.encode_to_vec(), cors_origin),
                Err(e) => retryable_error_response(e.message, cors_origin),
            }
        }
        "/v1/metrics" => {
            let request = match ExportMetricsServiceRequest::decode(body) {
                Ok(request) => request,
                Err(e) => return decode_error_response(e, cors_origin),
            };
            match collector.handle_metrics(request, &ctx).await {
                Ok(response) => protobuf_response(response.encode_to_vec(), cors_origin),
                Err(e) => retryable_error_response(e.message, cors_origin),
            }
        }
        _ => unreachable!("path validated above"),
    }
}

enum GunzipError {
    TooLarge,
    Invalid,
}

/// Decompresses a gzip body with a hard cap on the decompressed size to
/// guard against decompression bombs.
fn gunzip(data: &[u8], max_bytes: usize) -> Result<Bytes, GunzipError> {
    let mut decoder = flate2::read::GzDecoder::new(data);
    let mut out = Vec::new();
    let mut buf = [0u8; 16 * 1024];
    loop {
        let n = decoder.read(&mut buf).map_err(|_| GunzipError::Invalid)?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(&buf[..n]);
        if out.len() > max_bytes {
            return Err(GunzipError::TooLarge);
        }
    }
    Ok(Bytes::from(out))
}

/// Resolves the Access-Control-Allow-Origin value for a request. `"*"` in
/// the allowlist short-circuits to a wildcard; otherwise the request origin
/// must match an entry exactly.
fn resolve_cors_origin(allowed: &[String], origin: Option<&str>) -> Option<String> {
    if allowed.iter().any(|entry| entry == "*") {
        return Some("*".to_string());
    }
    let origin = origin?;
    allowed
        .iter()
        .find(|entry| entry.as_str() == origin)
        .map(|_| origin.to_string())
}

fn apply_cors(
    mut builder: hyper::http::response::Builder,
    cors_origin: Option<String>,
) -> hyper::http::response::Builder {
    if let Some(origin) = cors_origin
        && let Ok(value) = HeaderValue::from_str(&origin)
    {
        builder = builder.header(header::ACCESS_CONTROL_ALLOW_ORIGIN, value);
    }
    builder
}

fn preflight_response(cors_origin: Option<String>) -> Response<Full<Bytes>> {
    apply_cors(
        Response::builder()
            .status(StatusCode::NO_CONTENT)
            .header(header::ACCESS_CONTROL_ALLOW_METHODS, "POST, OPTIONS")
            .header(
                header::ACCESS_CONTROL_ALLOW_HEADERS,
                "Content-Type, Content-Encoding, Authorization, X-Serviceradar-Ingestion-Key",
            )
            .header(header::ACCESS_CONTROL_MAX_AGE, "3600"),
        cors_origin,
    )
    .body(Full::new(Bytes::new()))
    .unwrap()
}

fn protobuf_response(payload: Vec<u8>, cors_origin: Option<String>) -> Response<Full<Bytes>> {
    apply_cors(
        Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF),
        cors_origin,
    )
    .body(Full::new(Bytes::from(payload)))
    .unwrap()
}

fn error_response(
    status: StatusCode,
    message: String,
    cors_origin: Option<String>,
) -> Response<Full<Bytes>> {
    apply_cors(
        Response::builder()
            .status(status)
            .header(header::CONTENT_TYPE, "text/plain; charset=utf-8"),
        cors_origin,
    )
    .body(Full::new(Bytes::from(message)))
    .unwrap()
}

fn decode_error_response(
    error: prost::DecodeError,
    cors_origin: Option<String>,
) -> Response<Full<Bytes>> {
    error_response(
        StatusCode::BAD_REQUEST,
        format!("failed to decode OTLP protobuf payload: {error}"),
        cors_origin,
    )
}

/// 503 with Retry-After so stock OTLP exporters back off and retransmit
/// instead of dropping the batch.
fn retryable_error_response(message: String, cors_origin: Option<String>) -> Response<Full<Bytes>> {
    apply_cors(
        Response::builder()
            .status(StatusCode::SERVICE_UNAVAILABLE)
            .header(header::RETRY_AFTER, "1")
            .header(header::CONTENT_TYPE, "text/plain; charset=utf-8"),
        cors_origin,
    )
    .body(Full::new(Bytes::from(message)))
    .unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::opentelemetry::proto::collector::trace::v1::ExportTraceServiceResponse;
    use std::io::Write;

    fn test_options() -> HttpServerOptions {
        HttpServerOptions {
            addr: "127.0.0.1:0".parse().unwrap(),
            allowed_origins: vec!["*".to_string()],
            max_request_bytes: 1024 * 1024,
            tls_identity: None,
            auth: Arc::new(IngestAuth::disabled()),
            rum: Arc::new(crate::rum::RumRuntime::new(
                crate::config::RumConfig::default(),
                Arc::new(crate::rum::policy::RumPolicyCache::default()),
            )),
        }
    }

    /// Options with token enforcement on: one token "secret-a" -> "tenant-a".
    fn test_options_with_auth() -> HttpServerOptions {
        let mut options = test_options();
        options.auth = Arc::new(
            IngestAuth::from_config(&crate::config::AuthConfig {
                enabled: true,
                tokens: vec![crate::config::AuthTokenEntry {
                    identity: "tenant-a".to_string(),
                    token: Some("secret-a".to_string()),
                    token_file: None,
                }],
            })
            .unwrap(),
        );
        options
    }

    async fn test_collector() -> ServiceRadarCollector {
        ServiceRadarCollector::new(None).await.unwrap()
    }

    fn protobuf_headers() -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static(CONTENT_TYPE_PROTOBUF),
        );
        headers
    }

    async fn response_bytes(response: Response<Full<Bytes>>) -> Bytes {
        response.into_body().collect().await.unwrap().to_bytes()
    }

    struct UnreadBody;

    impl hyper::body::Body for UnreadBody {
        type Data = Bytes;
        type Error = Infallible;

        fn poll_frame(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Option<Result<hyper::body::Frame<Bytes>, Infallible>>> {
            panic!("rejected request body must not be polled");
        }
    }

    #[tokio::test]
    async fn header_rejections_and_saturation_do_not_read_bodies() {
        let collector = test_collector().await;
        let enforced = test_options_with_auth();
        let anonymous = test_options();
        let requests = Semaphore::new(1);
        for (options, method, path, content_type, encoding, expected) in [
            (
                &enforced,
                Method::POST,
                "/v1/traces",
                CONTENT_TYPE_PROTOBUF,
                "identity",
                StatusCode::UNAUTHORIZED,
            ),
            (
                &enforced,
                Method::OPTIONS,
                "/v1/traces",
                "",
                "",
                StatusCode::NO_CONTENT,
            ),
            (
                &anonymous,
                Method::GET,
                "/v1/traces",
                CONTENT_TYPE_PROTOBUF,
                "identity",
                StatusCode::METHOD_NOT_ALLOWED,
            ),
            (
                &anonymous,
                Method::POST,
                "/unknown",
                CONTENT_TYPE_PROTOBUF,
                "identity",
                StatusCode::NOT_FOUND,
            ),
            (
                &anonymous,
                Method::POST,
                "/v1/traces",
                "application/json",
                "identity",
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
            ),
            (
                &anonymous,
                Method::POST,
                "/v1/traces",
                CONTENT_TYPE_PROTOBUF,
                "unknown",
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
            ),
        ] {
            let request = Request::builder()
                .method(method)
                .uri(path)
                .header(header::CONTENT_TYPE, content_type)
                .header(header::CONTENT_ENCODING, encoding)
                .body(UnreadBody)
                .unwrap();
            let response = handle_request(
                request,
                options,
                &collector,
                RequestLimits {
                    otlp: &requests,
                    rum: &requests,
                },
                None,
            )
            .await;
            assert_eq!(response.status(), expected);
            assert_eq!(response.headers()[header::ACCESS_CONTROL_ALLOW_ORIGIN], "*");
        }
        let held = requests.acquire().await.unwrap();
        let request = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .body(UnreadBody)
            .unwrap();
        assert_eq!(
            handle_request(
                request,
                &anonymous,
                &collector,
                RequestLimits {
                    otlp: &requests,
                    rum: &requests
                },
                None
            )
            .await
            .status(),
            StatusCode::SERVICE_UNAVAILABLE
        );
        drop(held);
        let request = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .header("x-serviceradar-ingestion-key", "secret-a")
            .body(Full::new(empty_traces_body()))
            .unwrap();
        assert_eq!(
            handle_request(
                request,
                &enforced,
                &collector,
                RequestLimits {
                    otlp: &requests,
                    rum: &requests
                },
                None
            )
            .await
            .status(),
            StatusCode::OK
        );
        assert_eq!(requests.available_permits(), 1);
    }

    struct PendingBody;

    impl hyper::body::Body for PendingBody {
        type Data = Bytes;
        type Error = Infallible;

        fn poll_frame(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Option<Result<hyper::body::Frame<Bytes>, Infallible>>> {
            std::task::Poll::Pending
        }
    }

    #[tokio::test(start_paused = true)]
    async fn stalled_body_times_out_and_releases_admission() {
        let collector = test_collector().await;
        let options = test_options();
        let requests = Semaphore::new(1);
        let request = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .body(PendingBody)
            .unwrap();
        assert_eq!(
            handle_request(
                request,
                &options,
                &collector,
                RequestLimits {
                    otlp: &requests,
                    rum: &requests
                },
                None
            )
            .await
            .status(),
            StatusCode::REQUEST_TIMEOUT
        );
        assert_eq!(requests.available_permits(), 1);
        let request = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .body(Full::new(empty_traces_body()))
            .unwrap();
        assert_eq!(
            handle_request(
                request,
                &options,
                &collector,
                RequestLimits {
                    otlp: &requests,
                    rum: &requests
                },
                None
            )
            .await
            .status(),
            StatusCode::OK
        );
    }

    #[tokio::test]
    async fn body_limit_rejection_releases_request_admission() {
        let collector = test_collector().await;
        let mut options = test_options();
        options.max_request_bytes = 8;
        let requests = Semaphore::new(1);
        let request = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .body(Full::new(Bytes::from_static(b"synthetic")))
            .unwrap();
        assert_eq!(
            handle_request(
                request,
                &options,
                &collector,
                RequestLimits {
                    otlp: &requests,
                    rum: &requests
                },
                None
            )
            .await
            .status(),
            StatusCode::PAYLOAD_TOO_LARGE
        );
        assert_eq!(requests.available_permits(), 1);
    }

    #[tokio::test]
    async fn post_protobuf_traces_returns_ok_protobuf_response() {
        let collector = test_collector().await;
        let options = test_options();
        let body = Bytes::from(
            ExportTraceServiceRequest {
                resource_spans: vec![],
            }
            .encode_to_vec(),
        );

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &protobuf_headers(),
            body,
            &options,
            &collector,
            Some("*".to_string()),
        )
        .await;

        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers().get(header::CONTENT_TYPE).unwrap(),
            CONTENT_TYPE_PROTOBUF
        );
        assert_eq!(
            response
                .headers()
                .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
                .unwrap(),
            "*"
        );

        let payload = response_bytes(response).await;
        let decoded = ExportTraceServiceResponse::decode(payload).unwrap();
        assert!(decoded.partial_success.is_none());
    }

    #[tokio::test]
    async fn post_gzip_protobuf_traces_is_decompressed() {
        let collector = test_collector().await;
        let options = test_options();

        let raw = ExportTraceServiceRequest {
            resource_spans: vec![],
        }
        .encode_to_vec();
        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        encoder.write_all(&raw).unwrap();
        let gzipped = Bytes::from(encoder.finish().unwrap());

        let mut headers = protobuf_headers();
        headers.insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &headers,
            gzipped,
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn post_json_returns_415_with_guidance() {
        let collector = test_collector().await;
        let options = test_options();

        let mut headers = HeaderMap::new();
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &headers,
            Bytes::from_static(b"{\"resourceSpans\":[]}"),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE);
        let body = String::from_utf8(response_bytes(response).await.to_vec()).unwrap();
        assert!(body.contains("OTLP/JSON is not supported"));
        assert!(body.contains("application/x-protobuf"));
    }

    #[tokio::test]
    async fn get_method_returns_405() {
        let collector = test_collector().await;
        let options = test_options();

        let response = handle_otlp(
            &Method::GET,
            "/v1/traces",
            &protobuf_headers(),
            Bytes::new(),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::METHOD_NOT_ALLOWED);
    }

    #[tokio::test]
    async fn unknown_path_returns_404() {
        let collector = test_collector().await;
        let options = test_options();

        let response = handle_otlp(
            &Method::POST,
            "/v1/profiles",
            &protobuf_headers(),
            Bytes::new(),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn malformed_protobuf_returns_400() {
        let collector = test_collector().await;
        let options = test_options();

        let response = handle_otlp(
            &Method::POST,
            "/v1/logs",
            &protobuf_headers(),
            Bytes::from_static(&[0xff, 0xff, 0xff, 0xff]),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    }

    #[tokio::test]
    async fn oversized_gzip_body_returns_413() {
        let collector = test_collector().await;
        let mut options = test_options();
        options.max_request_bytes = 64;

        // Compresses tiny but decompresses to 10 KiB, exceeding the cap.
        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        encoder.write_all(&vec![0u8; 10 * 1024]).unwrap();
        let gzipped = Bytes::from(encoder.finish().unwrap());

        let mut headers = protobuf_headers();
        headers.insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));

        let response = handle_otlp(
            &Method::POST,
            "/v1/metrics",
            &headers,
            gzipped,
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
    }

    #[test]
    fn cors_origin_resolution() {
        let wildcard = vec!["*".to_string()];
        assert_eq!(
            resolve_cors_origin(&wildcard, Some("https://app.example.com")),
            Some("*".to_string())
        );
        assert_eq!(resolve_cors_origin(&wildcard, None), Some("*".to_string()));

        let strict = vec!["https://app.example.com".to_string()];
        assert_eq!(
            resolve_cors_origin(&strict, Some("https://app.example.com")),
            Some("https://app.example.com".to_string())
        );
        assert_eq!(
            resolve_cors_origin(&strict, Some("https://evil.example.com")),
            None
        );
        assert_eq!(resolve_cors_origin(&strict, None), None);
    }

    #[test]
    fn preflight_includes_cors_headers() {
        let response = preflight_response(Some("*".to_string()));
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            response
                .headers()
                .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
                .unwrap(),
            "*"
        );
        assert_eq!(
            response
                .headers()
                .get(header::ACCESS_CONTROL_ALLOW_METHODS)
                .unwrap(),
            "POST, OPTIONS"
        );
    }

    #[test]
    fn from_config_respects_enable_flag() {
        let mut config = Config::default();
        config.server.http.enabled = false;
        assert!(HttpServerOptions::from_config(&config).unwrap().is_none());

        config.server.http.enabled = true;
        let options = HttpServerOptions::from_config(&config).unwrap().unwrap();
        assert_eq!(options.addr, "0.0.0.0:4318".parse().unwrap());
        assert_eq!(options.allowed_origins, vec!["*".to_string()]);
        assert_eq!(options.max_request_bytes, 64 * 1024 * 1024);
        assert!(options.tls_identity.is_none());
    }

    #[test]
    fn from_config_skips_tls_identity_when_http_tls_disabled() {
        // tls_enabled=false must yield a plaintext listener without even
        // touching the grpc_tls cert files (paths here do not exist).
        let mut config = Config::default();
        config.server.http.tls_enabled = false;
        config.grpc_tls = Some(crate::config::GRPCTLSConfig {
            cert_policy_file: None,
            cert_file: "/nonexistent/server.pem".to_string(),
            key_file: "/nonexistent/server-key.pem".to_string(),
            ca_file: None,
            client_auth: Default::default(),
        });

        let options = HttpServerOptions::from_config(&config).unwrap().unwrap();
        assert!(options.tls_identity.is_none());
    }

    /// Minimal output backend capturing the [`IngestContext`] each publish
    /// receives, to assert HTTP-layer identity threading.
    #[derive(Default)]
    struct CaptureOutput {
        last_identity: std::sync::Mutex<Option<Option<String>>>,
    }

    impl CaptureOutput {
        fn record(&self, ctx: &IngestContext) {
            *self.last_identity.lock().unwrap() = Some(ctx.identity.clone());
        }
    }

    #[tonic::async_trait]
    impl crate::output::TelemetryOutput for CaptureOutput {
        async fn publish_traces(
            &self,
            _traces: &ExportTraceServiceRequest,
            ctx: &IngestContext,
        ) -> anyhow::Result<crate::output::PublishOutcome> {
            self.record(ctx);
            Ok(Default::default())
        }

        async fn publish_logs(
            &self,
            _logs: &ExportLogsServiceRequest,
            ctx: &IngestContext,
        ) -> anyhow::Result<crate::output::PublishOutcome> {
            self.record(ctx);
            Ok(Default::default())
        }

        async fn publish_raw_metrics(
            &self,
            _metrics: &ExportMetricsServiceRequest,
            ctx: &IngestContext,
        ) -> anyhow::Result<crate::output::PublishOutcome> {
            self.record(ctx);
            Ok(Default::default())
        }

        async fn publish_derived_metrics(
            &self,
            _metrics: &[crate::output::PerformanceMetric],
            ctx: &IngestContext,
        ) -> anyhow::Result<crate::output::PublishOutcome> {
            self.record(ctx);
            Ok(Default::default())
        }

        async fn publish_rum_beacon(
            &self,
            _web_property_id: &str,
            _beacon: &crate::rum_proto::RumBeaconV1,
        ) -> anyhow::Result<crate::output::PublishOutcome> {
            Ok(Default::default())
        }

        async fn publish_rum_metrics(
            &self,
            _web_property_id: &str,
            _metrics: &serviceradar_metric_proto::pb::MetricBatch,
        ) -> anyhow::Result<crate::output::PublishOutcome> {
            Ok(Default::default())
        }
    }

    fn empty_traces_body() -> Bytes {
        Bytes::from(
            ExportTraceServiceRequest {
                resource_spans: vec![],
            }
            .encode_to_vec(),
        )
    }

    #[tokio::test]
    async fn auth_enabled_missing_token_returns_401() {
        let collector = test_collector().await;
        let options = test_options_with_auth();

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &protobuf_headers(),
            empty_traces_body(),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        let body = String::from_utf8(response_bytes(response).await.to_vec()).unwrap();
        assert!(body.contains("x-serviceradar-ingestion-key"));
    }

    #[tokio::test]
    async fn auth_enabled_invalid_token_returns_401() {
        let collector = test_collector().await;
        let options = test_options_with_auth();

        let mut headers = protobuf_headers();
        headers.insert(
            crate::auth::INGESTION_KEY_HEADER,
            HeaderValue::from_static("wrong"),
        );

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &headers,
            empty_traces_body(),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        let body = String::from_utf8(response_bytes(response).await.to_vec()).unwrap();
        assert!(body.contains("invalid ingestion token"));
    }

    #[tokio::test]
    async fn auth_enabled_valid_ingestion_key_is_accepted() {
        let collector = test_collector().await;
        let options = test_options_with_auth();

        let mut headers = protobuf_headers();
        headers.insert(
            crate::auth::INGESTION_KEY_HEADER,
            HeaderValue::from_static("secret-a"),
        );

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &headers,
            empty_traces_body(),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn auth_enabled_bearer_alias_is_accepted_and_threads_identity() {
        let output = std::sync::Arc::new(CaptureOutput::default());
        let collector = ServiceRadarCollector::with_output(output.clone());
        let options = test_options_with_auth();

        let mut headers = protobuf_headers();
        headers.insert(
            header::AUTHORIZATION,
            HeaderValue::from_static("Bearer secret-a"),
        );

        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &headers,
            empty_traces_body(),
            &options,
            &collector,
            None,
        )
        .await;

        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            *output.last_identity.lock().unwrap(),
            Some(Some("tenant-a".to_string()))
        );
    }

    #[tokio::test]
    async fn auth_enabled_options_preflight_bypasses_auth() {
        let collector = test_collector().await;
        let options = test_options_with_auth();

        // No credentials at all: preflight must still succeed.
        let response = handle_otlp(
            &Method::OPTIONS,
            "/v1/traces",
            &HeaderMap::new(),
            Bytes::new(),
            &options,
            &collector,
            Some("*".to_string()),
        )
        .await;

        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            response
                .headers()
                .get(header::ACCESS_CONTROL_ALLOW_HEADERS)
                .unwrap(),
            "Content-Type, Content-Encoding, Authorization, X-Serviceradar-Ingestion-Key"
        );
    }

    #[tokio::test]
    async fn auth_disabled_allows_anonymous_and_attributes_matching_tokens() {
        let output = std::sync::Arc::new(CaptureOutput::default());
        let collector = ServiceRadarCollector::with_output(output.clone());
        // Enforcement off but a token is configured.
        let mut options = test_options_with_auth();
        options.auth = Arc::new(
            IngestAuth::from_config(&crate::config::AuthConfig {
                enabled: false,
                tokens: vec![crate::config::AuthTokenEntry {
                    identity: "tenant-a".to_string(),
                    token: Some("secret-a".to_string()),
                    token_file: None,
                }],
            })
            .unwrap(),
        );

        // Anonymous export passes with no identity.
        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &protobuf_headers(),
            empty_traces_body(),
            &options,
            &collector,
            None,
        )
        .await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(*output.last_identity.lock().unwrap(), Some(None));

        // A matching token still resolves the identity.
        let mut headers = protobuf_headers();
        headers.insert(
            crate::auth::INGESTION_KEY_HEADER,
            HeaderValue::from_static("secret-a"),
        );
        let response = handle_otlp(
            &Method::POST,
            "/v1/traces",
            &headers,
            empty_traces_body(),
            &options,
            &collector,
            None,
        )
        .await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            *output.last_identity.lock().unwrap(),
            Some(Some("tenant-a".to_string()))
        );
    }

    #[test]
    fn from_config_builds_auth_from_auth_section() {
        let mut config = Config::default();
        config.auth.enabled = true;
        config.auth.tokens = vec![crate::config::AuthTokenEntry {
            identity: "tenant-a".to_string(),
            token: Some("secret-a".to_string()),
            token_file: None,
        }];

        let options = HttpServerOptions::from_config(&config).unwrap().unwrap();
        assert!(options.auth.enabled());
        assert_eq!(
            options.auth.authenticate(Some("secret-a")).unwrap(),
            Some("tenant-a".to_string())
        );

        // Invalid auth config (enabled without tokens) must fail fast.
        let mut bad = Config::default();
        bad.auth.enabled = true;
        assert!(HttpServerOptions::from_config(&bad).is_err());
    }

    #[tokio::test]
    async fn rum_beacon_route_bypasses_otlp_auth_while_v1_traces_stays_gated() {
        use crate::rum::policy::RumPolicyCache;
        use crate::rum_proto::{WebPropertyRumPolicy, WebPropertyRumPolicySnapshot};

        let collector = test_collector().await;
        let mut options = test_options_with_auth();
        let cache = Arc::new(RumPolicyCache::from_snapshot(
            WebPropertyRumPolicySnapshot {
                version: 1,
                generated_at_unix_ms: 0,
                properties: vec![WebPropertyRumPolicy {
                    web_property_id: "01JWEBPROP0000000000000001".to_string(),
                    name: "shop".to_string(),
                    canonical_origin: "https://shop.example".to_string(),
                    allowed_origins: vec!["https://shop.example".to_string()],
                    allowed_query_keys: vec![],
                    trace_propagate_origins: vec![],
                    rum_site_key: "sr_rum_live_testkey".to_string(),
                    rum_enabled: true,
                    rum_sample_rate: 1.0,
                    anonymize_client_ip: true,
                    environment: "production".to_string(),
                    prefix_tags: vec![],
                }],
                global_prefix_tags: vec![],
            },
        ));
        options.rum = Arc::new(crate::rum::RumRuntime::new(
            crate::config::RumConfig::default(),
            cache,
        ));

        let requests = Semaphore::new(4);
        let rum_requests = Semaphore::new(4);
        let limits = RequestLimits {
            otlp: &requests,
            rum: &rum_requests,
        };

        // Unauthenticated OTLP /v1/traces still fails 401.
        let otlp_req = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .body(UnreadBody)
            .unwrap();
        let otlp_resp = handle_request(otlp_req, &options, &collector, limits, None).await;
        assert_eq!(otlp_resp.status(), StatusCode::UNAUTHORIZED);

        // A beacon without a site key in the header or query is refused before its body is read.
        for uri in ["/rum/v1/beacon", "/rum/v1/beacon?key=sr_rum_live_unknown"] {
            let keyless = Request::builder()
                .method(Method::POST)
                .uri(uri)
                .header(header::ORIGIN, "https://shop.example")
                .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
                .body(UnreadBody)
                .unwrap();
            let resp = handle_request(keyless, &options, &collector, limits, None).await;
            assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
        }

        // Saturated RUM admission does not consume OTLP request slots.
        let held_rum = rum_requests.acquire_many(4).await.unwrap();
        let rum_req = Request::builder()
            .method(Method::POST)
            .uri("/rum/v1/beacon?key=sr_rum_live_testkey")
            .header(header::ORIGIN, "https://shop.example")
            .body(UnreadBody)
            .unwrap();
        let rum_resp = handle_request(rum_req, &options, &collector, limits, None).await;
        assert_eq!(rum_resp.status(), StatusCode::SERVICE_UNAVAILABLE);
        let otlp_req = Request::builder()
            .method(Method::POST)
            .uri("/v1/traces")
            .header(header::CONTENT_TYPE, CONTENT_TYPE_PROTOBUF)
            .header("x-serviceradar-ingestion-key", "secret-a")
            .body(Full::new(empty_traces_body()))
            .unwrap();
        let otlp_resp = handle_request(otlp_req, &options, &collector, limits, None).await;
        assert_eq!(otlp_resp.status(), StatusCode::OK);
        drop(held_rum);

        // /rum/v1/beacon with valid rum_site_key & allowed Origin succeeds without OTLP token.
        let rum_req = Request::builder()
            .method(Method::POST)
            .uri("/rum/v1/beacon?key=sr_rum_live_testkey")
            .header(header::ORIGIN, "https://shop.example")
            .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
            .body(Full::new(Bytes::from_static(
                b"u=https%3A%2F%2Fshop.example%2F&t_page=420",
            )))
            .unwrap();
        let rum_resp = handle_request(rum_req, &options, &collector, limits, None).await;
        assert_eq!(rum_resp.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            rum_resp
                .headers()
                .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
                .unwrap(),
            "https://shop.example"
        );
        assert_eq!(rum_resp.headers().get(header::VARY).unwrap(), "Origin");
    }
}

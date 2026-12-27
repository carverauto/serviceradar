//! Minimal HTTP/1.1 keep-alive connection pool with RFC 9110 `Expect: 100-continue`.
//!
//! We manage HTTP/1.1 framing directly so a `307 Temporary Redirect` (or header-only
//! rejection such as "Label Already Exists") never causes the request body to be
//! transmitted to the FE or on a half-closed socket.

mod wire;

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use bytes::{Bytes, BytesMut};
use http::HeaderMap;
use rustls::pki_types::ServerName;
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio::time::Instant;
use tokio_rustls::TlsConnector;

use self::wire::{PooledConn, READ_CHUNK_SIZE, Transport, exchange};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct AuthorityKey {
    pub scheme: Scheme,
    pub host: String,
    pub port: u16,
}

impl AuthorityKey {
    pub fn bracketed_host(&self) -> String {
        if self.host.contains(':') {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        }
    }

    pub fn socket_addr(&self) -> String {
        format!("{}:{}", self.bracketed_host(), self.port)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum Scheme {
    Http,
    Https,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ParsedUrl {
    pub authority: AuthorityKey,
    pub target: String,
    pub path: String,
}

impl ParsedUrl {
    pub fn parse(raw: &str) -> Result<Self, String> {
        let (scheme, rest) = if let Some(r) = raw.strip_prefix("http://") {
            (Scheme::Http, r)
        } else if let Some(r) = raw.strip_prefix("https://") {
            (Scheme::Https, r)
        } else {
            return Err(format!("unsupported URL scheme: {raw}"));
        };

        let (auth_part, target) = match rest.find(['/', '?']) {
            Some(idx) => {
                let (a, t) = rest.split_at(idx);
                if t.starts_with('?') {
                    (a, format!("/{t}"))
                } else {
                    (a, t.to_owned())
                }
            }
            None => (rest, "/".to_owned()),
        };

        if auth_part.is_empty() {
            return Err(format!("missing host in URL: {raw}"));
        }

        let default_port = match scheme {
            Scheme::Http => 80,
            Scheme::Https => 443,
        };

        let (host, port) = if let Some(bracketed) = auth_part.strip_prefix('[') {
            let close = bracketed
                .find(']')
                .ok_or_else(|| format!("unclosed IPv6 host in URL: {raw}"))?;
            let host = bracketed[..close].to_owned();
            let after = &bracketed[close + 1..];
            let port = if after.is_empty() {
                default_port
            } else if let Some(p) = after.strip_prefix(':') {
                p.parse::<u16>()
                    .map_err(|_| format!("invalid port in URL: {raw}"))?
            } else {
                return Err(format!("invalid authority in URL: {raw}"));
            };
            (host, port)
        } else if let Some((h, p)) = auth_part.rsplit_once(':') {
            if h.is_empty() {
                return Err(format!("missing host in URL: {raw}"));
            }
            let port = p
                .parse::<u16>()
                .map_err(|_| format!("invalid port in URL: {raw}"))?;
            (h.to_owned(), port)
        } else {
            (auth_part.to_owned(), default_port)
        };

        let path = target
            .split_once('?')
            .map_or(target.as_str(), |(p, _)| p)
            .to_owned();

        Ok(Self {
            authority: AuthorityKey { scheme, host, port },
            target,
            path,
        })
    }

    pub fn host_header(&self) -> String {
        let default_port = match self.authority.scheme {
            Scheme::Http => 80,
            Scheme::Https => 443,
        };
        if self.authority.port == default_port {
            self.authority.bracketed_host()
        } else {
            self.authority.socket_addr()
        }
    }

    pub fn resolve_redirect(&self, location: &str) -> Result<Self, String> {
        let next = self.resolve_location(location)?;
        if self.authority.scheme == Scheme::Https && next.authority.scheme == Scheme::Http {
            return Err(format!(
                "refusing HTTPS to HTTP redirect to {}",
                next.authority.socket_addr()
            ));
        }
        Ok(next)
    }

    pub fn resolve_location(&self, location: &str) -> Result<Self, String> {
        let location = location.trim();
        if location.starts_with("http://") || location.starts_with("https://") {
            return Self::parse(location);
        }
        let scheme_str = match self.authority.scheme {
            Scheme::Http => "http",
            Scheme::Https => "https",
        };
        let origin = format!("{scheme_str}://{}", self.host_header());
        if location.starts_with('/') {
            Self::parse(&format!("{origin}{location}"))
        } else {
            let base_dir = match self.path.rfind('/') {
                Some(idx) => &self.path[..=idx],
                None => "/",
            };
            Self::parse(&format!("{origin}{base_dir}{location}"))
        }
    }
}

pub(crate) struct HttpResponse {
    pub status: u16,
    pub headers: HeaderMap,
    pub body: Bytes,
}

#[derive(Debug)]
pub(crate) enum ConnError {
    BeforeBodySend(String),
    AfterBodySend(String),
    InvalidUrl(String),
    InvalidHeader(String),
}

pub(crate) fn validate_header(name: &str, value: &str) -> Result<(), String> {
    let name_ok = !name.is_empty()
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b));
    if !name_ok {
        return Err(format!("invalid HTTP header name: {name:?}"));
    }
    if value.bytes().any(|b| (b < 0x20 && b != b'\t') || b == 0x7f) {
        return Err(format!(
            "invalid characters in HTTP header value for {name}"
        ));
    }
    Ok(())
}

pub(crate) struct ConnectionPool {
    idle: Mutex<HashMap<AuthorityKey, Vec<PooledConn>>>,
    max_idle_per_authority: usize,
    connect_timeout: Duration,
    tls_config: Option<Arc<rustls::ClientConfig>>,
}

impl ConnectionPool {
    pub fn new(
        max_idle_per_authority: usize,
        connect_timeout: Duration,
        tls_config: Option<Arc<rustls::ClientConfig>>,
    ) -> Self {
        Self {
            idle: Mutex::new(HashMap::new()),
            max_idle_per_authority,
            connect_timeout,
            tls_config,
        }
    }

    async fn take(&self, key: &AuthorityKey) -> Option<PooledConn> {
        let mut guard = self.idle.lock().await;
        guard.get_mut(key).and_then(Vec::pop)
    }

    async fn put(&self, key: AuthorityKey, conn: PooledConn) {
        if self.max_idle_per_authority == 0 {
            return;
        }
        let mut guard = self.idle.lock().await;
        let bucket = guard.entry(key).or_default();
        if bucket.len() < self.max_idle_per_authority {
            bucket.push(conn);
        }
    }

    async fn connect(
        &self,
        key: &AuthorityKey,
        deadline: Instant,
    ) -> Result<PooledConn, ConnError> {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(ConnError::BeforeBodySend("connect timeout".to_owned()));
        }
        let timeout = remaining.min(self.connect_timeout);
        let addr = key.socket_addr();

        let tcp = tokio::time::timeout(timeout, TcpStream::connect(&addr))
            .await
            .map_err(|_| ConnError::BeforeBodySend(format!("connect timeout to {addr}")))?
            .map_err(|e| ConnError::BeforeBodySend(format!("connect failed to {addr}: {e}")))?;

        let _ = tcp.set_nodelay(true);

        let stream = match key.scheme {
            Scheme::Http => Transport::Plain(tcp),
            Scheme::Https => {
                let tls_cfg = self.tls_config.clone().ok_or_else(|| {
                    ConnError::InvalidUrl(format!("HTTPS requested for {addr} without tls_config"))
                })?;
                let server_name = ServerName::try_from(key.host.clone()).map_err(|_| {
                    ConnError::InvalidUrl(format!("invalid TLS server name: {}", key.host))
                })?;
                let connector = TlsConnector::from(tls_cfg);
                let tls = tokio::time::timeout(timeout, connector.connect(server_name, tcp))
                    .await
                    .map_err(|_| {
                        ConnError::BeforeBodySend(format!("TLS handshake timeout to {addr}"))
                    })?
                    .map_err(|e| {
                        ConnError::BeforeBodySend(format!("TLS handshake failed to {addr}: {e}"))
                    })?;
                Transport::Tls(Box::new(tls))
            }
        };

        Ok(PooledConn {
            stream,
            read_buf: BytesMut::with_capacity(READ_CHUNK_SIZE),
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send(
        &self,
        url: &ParsedUrl,
        method: &str,
        headers: &[(String, String)],
        body: Option<&Bytes>,
        expect_continue: bool,
        continue_wait: Duration,
        deadline: Instant,
    ) -> Result<HttpResponse, ConnError> {
        if url.target.bytes().any(|b| b <= 0x20 || b == 0x7f) {
            return Err(ConnError::InvalidHeader(format!(
                "invalid characters in request target: {:?}",
                url.target
            )));
        }
        for (k, v) in headers {
            validate_header(k, v).map_err(ConnError::InvalidHeader)?;
        }
        let mut head = BytesMut::with_capacity(512);
        head.extend_from_slice(method.as_bytes());
        head.extend_from_slice(b" ");
        head.extend_from_slice(url.target.as_bytes());
        head.extend_from_slice(b" HTTP/1.1\r\n");
        head.extend_from_slice(b"host: ");
        head.extend_from_slice(url.host_header().as_bytes());
        head.extend_from_slice(b"\r\n");

        for (k, v) in headers {
            head.extend_from_slice(k.as_bytes());
            head.extend_from_slice(b": ");
            head.extend_from_slice(v.as_bytes());
            head.extend_from_slice(b"\r\n");
        }
        if let Some(b) = body {
            head.extend_from_slice(b"content-length: ");
            head.extend_from_slice(b.len().to_string().as_bytes());
            head.extend_from_slice(b"\r\n");
        }
        if expect_continue && body.is_some() {
            head.extend_from_slice(b"expect: 100-continue\r\n");
        }
        head.extend_from_slice(b"\r\n");
        let head = head.freeze();

        // Try one pooled connection first; if it fails before sending the body,
        // transparently open a fresh connection once.
        if let Some(conn) = self.take(&url.authority).await {
            match exchange(conn, &head, body, expect_continue, continue_wait, deadline).await {
                Ok((resp, reusable)) => {
                    if let Some(c) = reusable {
                        self.put(url.authority.clone(), c).await;
                    }
                    return Ok(resp);
                }
                Err(ConnError::BeforeBodySend(_)) => {}
                Err(e) => return Err(e),
            }
        }

        let conn = self.connect(&url.authority, deadline).await?;
        let (resp, reusable) =
            exchange(conn, &head, body, expect_continue, continue_wait, deadline).await?;
        if let Some(c) = reusable {
            self.put(url.authority.clone(), c).await;
        }
        Ok(resp)
    }
}

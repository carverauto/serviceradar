// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

const SYSTEM_CA_PATHS: [&str; 3] = [
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/cert.pem",
];

#[derive(Clone)]
pub(super) struct ValidatedNatsEndpoint {
    sanitized_url: String,
    host_port: String,
    server_host: Option<String>,
    use_tls: bool,
    tls_first: bool,
    ca_file: Option<String>,
    ca_pem: Option<Vec<u8>>,
    cert_file: Option<String>,
    key_file: Option<String>,
    client_cert_pem: Option<Vec<u8>>,
    client_key_pem: Option<Vec<u8>>,
    creds_file: Option<String>,
    inbox_prefix: Option<String>,
    push_auth: AuthConfig,
}

impl ValidatedNatsEndpoint {
    pub(super) fn parse(config: &DaemonConfig) -> Result<Self> {
        events::validate_route(config)?;
        let raw = config.nats_url.trim();
        let (is_tls_scheme, rest) = if let Some(r) = raw.strip_prefix("tls://") {
            (true, r)
        } else if let Some(r) = raw.strip_prefix("nats://") {
            (false, r)
        } else {
            anyhow::bail!("unsupported NATS URL scheme; expected nats:// or tls://");
        };
        let authority = rest.split('/').next().unwrap_or("");
        ensure!(
            !authority.contains('@'),
            "NATS URL userinfo credentials are unsupported; use nats_creds_file"
        );
        ensure!(!authority.is_empty(), "empty NATS server host:port");
        let host_port = authority.to_owned();
        let server_host = if let Some(stripped) = authority.strip_prefix('[') {
            stripped.split_once(']').map(|(h, _)| h.to_owned())
        } else {
            authority
                .rsplit_once(':')
                .map(|(h, _)| h.to_owned())
                .filter(|h| !h.is_empty())
        };
        let sanitized_url = format!(
            "{}://{host_port}",
            if is_tls_scheme { "tls" } else { "nats" }
        );

        ensure!(
            config.nats_cert_file.is_some() == config.nats_key_file.is_some(),
            "nats_cert_file and nats_key_file must both be configured for NATS mTLS"
        );

        let use_tls = is_tls_scheme
            || config.nats_tls_first
            || config.nats_ca_file.is_some()
            || config.nats_cert_file.is_some();

        let (ca_pem, client_cert_pem, client_key_pem) = if use_tls {
            let ca_bytes = if let Some(path) = config.nats_ca_file.as_deref() {
                let bytes =
                    std::fs::read(path).with_context(|| format!("read NATS CA file '{path}'"))?;
                ensure!(!bytes.is_empty(), "empty NATS CA file '{path}'");
                bytes
            } else {
                load_system_ca_pem()
                    .context("NATS TLS requires nats_ca_file or readable system trust roots")?
            };
            let cert_bytes = match config.nats_cert_file.as_deref() {
                Some(path) => {
                    let bytes = std::fs::read(path)
                        .with_context(|| format!("read NATS client cert '{path}'"))?;
                    ensure!(!bytes.is_empty(), "empty NATS client cert '{path}'");
                    Some(bytes)
                }
                None => None,
            };
            let key_bytes = match config.nats_key_file.as_deref() {
                Some(path) => {
                    let bytes = std::fs::read(path)
                        .with_context(|| format!("read NATS client key '{path}'"))?;
                    ensure!(!bytes.is_empty(), "empty NATS client key '{path}'");
                    Some(bytes)
                }
                None => None,
            };
            (Some(ca_bytes), cert_bytes, key_bytes)
        } else {
            (None, None, None)
        };

        let inbox_prefix = match config.nats_inbox_prefix.as_deref() {
            Some(raw) => {
                let trimmed = raw.trim().trim_end_matches('.');
                ensure!(
                    !trimmed.is_empty()
                        && !trimmed.starts_with('.')
                        && !trimmed.contains("..")
                        && !trimmed.contains('*')
                        && !trimmed.contains('>')
                        && trimmed
                            .bytes()
                            .all(|b| b.is_ascii_graphic() && b != b'*' && b != b'>'),
                    "invalid nats_inbox_prefix '{raw}'"
                );
                Some(trimmed.to_owned())
            }
            None => None,
        };

        let push_auth = match config.nats_creds_file.as_deref() {
            Some(path) => parse_nats_creds_file(path)?,
            None => AuthConfig::None,
        };

        Ok(Self {
            sanitized_url,
            host_port,
            server_host,
            use_tls,
            tls_first: config.nats_tls_first,
            ca_file: config.nats_ca_file.clone(),
            ca_pem,
            cert_file: config.nats_cert_file.clone(),
            key_file: config.nats_key_file.clone(),
            client_cert_pem,
            client_key_pem,
            creds_file: config.nats_creds_file.clone(),
            inbox_prefix,
            push_auth,
        })
    }
}

fn load_system_ca_pem() -> Result<Vec<u8>> {
    SYSTEM_CA_PATHS
        .into_iter()
        .find_map(|p| std::fs::read(p).ok().filter(|b| !b.is_empty()))
        .ok_or_else(|| anyhow::anyhow!("no readable system CA bundle found"))
}

pub fn load_root_store(
    inline_ca_pem: Option<&[u8]>,
    fallback_ca_file: Option<&str>,
) -> Result<rustls::RootCertStore> {
    let mut roots = rustls::RootCertStore::empty();
    let pem_bytes = if let Some(inline) = inline_ca_pem.filter(|b| !b.is_empty()) {
        Some(inline.to_vec())
    } else if let Some(path) = fallback_ca_file.filter(|p| !p.trim().is_empty()) {
        Some(std::fs::read(path).with_context(|| format!("read CA file {path}"))?)
    } else {
        load_system_ca_pem().ok()
    };
    if let Some(bytes) = pem_bytes {
        let mut cursor = std::io::Cursor::new(bytes);
        let certs: Vec<_> = rustls_pemfile::certs(&mut cursor)
            .collect::<std::result::Result<Vec<_>, _>>()
            .context("parse CA PEM")?;
        for cert in certs {
            roots.add(cert).context("add CA cert")?;
        }
    }
    ensure!(!roots.is_empty(), "no trust anchor CA certificates loaded");
    Ok(roots)
}

pub fn parse_nats_creds_file(path: &str) -> Result<AuthConfig> {
    let text =
        std::fs::read_to_string(path).with_context(|| format!("read NATS creds file {path}"))?;
    let jwt = extract_pem_block(&text, "NATS USER JWT")
        .context("missing NATS USER JWT block in creds file")?;
    let seed = extract_pem_block(&text, "USER NKEY SEED")
        .context("missing USER NKEY SEED block in creds file")?;
    Ok(AuthConfig::Creds { jwt, seed })
}

fn extract_pem_block(text: &str, label: &str) -> Option<String> {
    let begin = format!("BEGIN {label}");
    let end = format!("END {label}");
    let start_idx = text.find(&begin)?;
    let after_begin = text[start_idx..].find('\n')? + start_idx + 1;
    let end_idx = text[after_begin..].find(&end)? + after_begin;
    let line_start = text[after_begin..end_idx]
        .rfind('\n')
        .map_or(end_idx, |p| after_begin + p);
    let body: String = text[after_begin..line_start]
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with("---"))
        .collect();
    (!body.is_empty()).then_some(body)
}

pub(super) async fn connect_nats_until_shutdown(
    config: &DaemonConfig,
    nats_cfg: &ValidatedNatsEndpoint,
    role: &str,
    stop: &mut watch::Receiver<bool>,
) -> Option<async_nats::Client> {
    tokio::select! {
        biased;
        _ = stop.wait_for(|&s| s) => None,
        client = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match connect_nats_validated(&config.replica_id, nats_cfg, role).await {
                    Ok(c) => break c,
                    Err(err) => warn!(role, error = %format!("{err:#}"), "NATS connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(client),
    }
}

pub async fn connect_nats(config: &DaemonConfig, role: &str) -> Result<async_nats::Client> {
    let nats_cfg = ValidatedNatsEndpoint::parse(config)?;
    connect_nats_validated(&config.replica_id, &nats_cfg, role).await
}

async fn connect_nats_validated(
    replica_id: &str,
    nats_cfg: &ValidatedNatsEndpoint,
    role: &str,
) -> Result<async_nats::Client> {
    let mut opts = async_nats::ConnectOptions::new().name(format!("gnmi-{replica_id}-{role}"));
    if nats_cfg.use_tls {
        opts = opts.require_tls(true);
        if let Some(ca) = &nats_cfg.ca_file {
            opts = opts.add_root_certificates(ca.into());
        }
        if let (Some(cert), Some(key)) = (&nats_cfg.cert_file, &nats_cfg.key_file) {
            opts = opts.add_client_certificate(cert.into(), key.into());
        }
        if nats_cfg.tls_first {
            opts = opts.tls_first();
        }
    }
    if let Some(prefix) = &nats_cfg.inbox_prefix {
        opts = opts.custom_inbox_prefix(prefix);
    }
    if let Some(creds) = &nats_cfg.creds_file {
        opts = opts
            .credentials_file(creds)
            .await
            .with_context(|| format!("load NATS creds '{creds}'"))?;
    }
    opts.connect(&nats_cfg.sanitized_url)
        .await
        .with_context(|| format!("connect NATS at {}", nats_cfg.sanitized_url))
}

pub(super) async fn connect_push_publisher(
    nats_cfg: &ValidatedNatsEndpoint,
    stop: &mut watch::Receiver<bool>,
) -> Option<Publisher> {
    tokio::select! {
        biased;
        _ = stop.wait_for(|&s| s) => None,
        pub_res = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match try_connect_publisher(nats_cfg).await {
                    Ok(p) => break p,
                    Err(err) => warn!(error = %format!("{err:#}"), "jetstream-push Publisher connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(pub_res),
    }
}

pub(super) async fn try_connect_publisher(nats_cfg: &ValidatedNatsEndpoint) -> Result<Publisher> {
    let addr = tokio::net::lookup_host(&nats_cfg.host_port)
        .await
        .with_context(|| format!("resolve NATS host '{}'", nats_cfg.host_port))?
        .next()
        .with_context(|| format!("no IP resolved for '{}'", nats_cfg.host_port))?;

    let mut cfg = PublisherConfig::plain(addr);
    cfg.server_name = nats_cfg.server_host.clone();
    if nats_cfg.use_tls {
        let ca_pem = nats_cfg
            .ca_pem
            .clone()
            .ok_or_else(|| anyhow::anyhow!("missing NATS TLS trust roots"))?;
        cfg.tls = Some(PushTlsConfig {
            ca_pem,
            client_cert_pem: nats_cfg.client_cert_pem.clone(),
            client_key_pem: nats_cfg.client_key_pem.clone(),
            tls_first: nats_cfg.tls_first,
            client_config: None,
        });
    }
    cfg.auth = nats_cfg.push_auth.clone();
    cfg.inbox_prefix = nats_cfg.inbox_prefix.clone();
    Publisher::connect(cfg)
        .await
        .context("jetstream-push connect")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nats_endpoint_validation_rejects_userinfo_mismatched_mtls_and_enforces_tls() {
        let bad_userinfo = DaemonConfig {
            nats_url: "tls://user:supersecret@127.0.0.1:4222".into(),
            ..DaemonConfig::default()
        };
        let err = ValidatedNatsEndpoint::parse(&bad_userinfo)
            .err()
            .expect("userinfo URL must fail");
        let msg = format!("{err:#}");
        assert!(!msg.contains("supersecret"));

        let bad_mtls = DaemonConfig {
            nats_url: "nats://127.0.0.1:4222".into(),
            nats_cert_file: Some("/nonexistent/cert.pem".into()),
            nats_key_file: None,
            ..DaemonConfig::default()
        };
        assert!(ValidatedNatsEndpoint::parse(&bad_mtls).is_err());

        let bad_scheme = DaemonConfig {
            nats_url: "http://127.0.0.1:4222".into(),
            ..DaemonConfig::default()
        };
        assert!(ValidatedNatsEndpoint::parse(&bad_scheme).is_err());

        let plain = DaemonConfig {
            nats_url: "nats://127.0.0.1:4222".into(),
            ..DaemonConfig::default()
        };
        let parsed = ValidatedNatsEndpoint::parse(&plain).unwrap();
        assert!(!parsed.use_tls);
        assert_eq!(parsed.sanitized_url, "nats://127.0.0.1:4222");
    }
}

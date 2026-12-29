//! Set up a collector's JetStream publisher with the same trust policy as
//! its control connection. Each connection must verify its own broker peer.

use crate::nats::{Guard, PeerGuard};
use async_nats::ServerAddr;
use jetstream_push::{
    PeerAuthorizer, PushClientOptions,
    worker::{WorkerConfigError, parse_endpoint_specs},
};
use std::{path::Path, sync::Arc, time::Duration};

#[derive(Clone, Copy)]
pub struct PushEndpoint<'a> {
    pub url: &'a str,
    pub creds_file: Option<&'a Path>,
    pub ca_file: Option<&'a Path>,
    pub cert_file: Option<&'a Path>,
    pub key_file: Option<&'a Path>,
}

/// The control connection consumes these parsed addresses. Build the
/// publisher only after the control connection has established its guard.
pub struct CheckedEndpoint<'a> {
    config: PushEndpoint<'a>,
    servers: Vec<ServerAddr>,
    managed: Option<(&'a Path, &'a Path, &'a Path)>,
}

fn invalid(reason: &str) -> WorkerConfigError {
    WorkerConfigError::Invalid(reason.into())
}

impl<'a> PushEndpoint<'a> {
    pub fn validate(self, managed_tls: bool) -> Result<CheckedEndpoint<'a>, WorkerConfigError> {
        let managed = if managed_tls {
            Some((
                self.ca_file
                    .ok_or_else(|| invalid("managed NATS TLS requires a CA file"))?,
                self.cert_file
                    .ok_or_else(|| invalid("managed NATS TLS requires a client certificate"))?,
                self.key_file
                    .ok_or_else(|| invalid("managed NATS TLS requires a private key"))?,
            ))
        } else {
            None
        };
        if self.cert_file.is_some() != self.key_file.is_some() {
            return Err(invalid(
                "NATS client certificate and private key must be supplied together",
            ));
        }

        let mut servers = Vec::new();
        for raw in self.url.split(',').map(str::trim).filter(|s| !s.is_empty()) {
            if raw.contains('@') {
                return Err(invalid(
                    "NATS URL userinfo is unsupported; use a credentials file",
                ));
            }
            let server = raw
                .parse::<ServerAddr>()
                .map_err(|_| invalid("invalid NATS endpoint"))?;
            let url = server.clone().into_inner();
            if !matches!(server.scheme(), "nats" | "tls") {
                return Err(invalid("unsupported NATS URL scheme"));
            }
            if server.has_user_pass() || !url.username().is_empty() || url.password().is_some() {
                return Err(invalid(
                    "NATS URL userinfo is unsupported; use a credentials file",
                ));
            }
            if url.host_str().is_none_or(str::is_empty) {
                return Err(invalid("empty host in NATS endpoint"));
            }
            if server.port() == 0 {
                return Err(invalid("NATS destination port must be nonzero"));
            }
            if !matches!(url.path(), "" | "/") || url.query().is_some() || url.fragment().is_some()
            {
                return Err(invalid(
                    "NATS endpoint must not contain a path, query, or fragment",
                ));
            }
            if (server.tls_required() || self.cert_file.is_some()) && self.ca_file.is_none() {
                return Err(invalid("NATS TLS requested with no CA certificate"));
            }
            servers.push(server);
        }
        if servers.is_empty() {
            return Err(invalid("no NATS endpoints configured"));
        }
        Ok(CheckedEndpoint {
            config: self,
            servers,
            managed,
        })
    }
}

impl CheckedEndpoint<'_> {
    pub fn servers(&self) -> &[ServerAddr] {
        &self.servers
    }

    pub fn options(
        &self,
        worker: &str,
        timeout: Duration,
        policy: Option<&Guard>,
    ) -> Result<PushClientOptions, async_nats::Error> {
        let (tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) = match (self.managed, policy) {
            (None, None) => (None, None),
            (Some((ca, cert, key)), Some(guard)) => {
                let (config, peer) = guard.peer_tls(self.servers(), ca, cert, key)?;
                (Some(config), Some(Arc::new(peer)))
            }
            _ => return Err(invalid("NATS control and publisher policies differ").into()),
        };
        let urls = self
            .servers
            .iter()
            .map(|server| {
                let url = server.clone().into_inner();
                let host = url.host_str().expect("validated non-empty NATS host");
                format!("{}://{}:{}", server.scheme(), host, server.port())
            })
            .collect::<Vec<_>>()
            .join(",");
        let cfg = &self.config;
        let endpoints = parse_endpoint_specs(
            &urls,
            cfg.creds_file,
            false,
            false,
            cfg.ca_file,
            cfg.cert_file,
            cfg.key_file,
            tls,
        )?;
        Ok(PushClientOptions::new(worker, endpoints, timeout).with_authorizer(authorizer))
    }
}

impl PeerAuthorizer for PeerGuard {
    fn ensure_authorized(&self) -> Result<(), String> {
        PeerGuard::ensure_authorized(self).map_err(|err| err.to_string())
    }

    fn on_disconnect(&self) {
        self.clear_peer();
    }

    fn refresh_policy(&self) {
        PeerGuard::refresh_policy(self);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn endpoint(url: &str) -> PushEndpoint<'_> {
        PushEndpoint {
            url,
            creds_file: None,
            ca_file: None,
            cert_file: None,
            key_file: None,
        }
    }

    #[test]
    fn zero_destination_ports_are_rejected_in_every_endpoint() {
        for url in ["nats://127.0.0.1:0", "nats://localhost:4222,[::1]:0"] {
            let err = endpoint(url)
                .validate(false)
                .err()
                .expect("zero port was accepted");
            assert!(matches!(err, WorkerConfigError::Invalid(_)));
            assert!(err.to_string().contains("port"), "{err}");
        }
    }

    #[test]
    fn unmanaged_tls_requires_both_halves_of_the_identity() {
        let path = Some(Path::new("/synthetic/absent/file.pem"));
        for (cert_file, key_file) in [(path, None), (None, path)] {
            let ep = PushEndpoint {
                ca_file: path,
                cert_file,
                key_file,
                ..endpoint("tls://localhost:4222")
            };
            let err = ep
                .validate(false)
                .err()
                .expect("incomplete client identity was accepted");
            assert!(matches!(err, WorkerConfigError::Invalid(_)));
            assert!(
                err.to_string().contains("certificate and private key"),
                "{err}"
            );
        }
    }

    #[test]
    fn validate_rejects_deterministic_endpoint_and_tls_errors_without_reading_files() {
        let missing = Path::new("/synthetic/absent/file.pem");
        let with_ca = PushEndpoint {
            url: "tls://user@127.0.0.1:4222",
            creds_file: Some(missing),
            ca_file: Some(missing),
            cert_file: Some(missing),
            key_file: Some(missing),
        };
        let err = with_ca
            .validate(true)
            .err()
            .expect("invalid settings accepted");
        assert!(matches!(err, WorkerConfigError::Invalid(_)), "{err:?}");
        assert!(err.to_string().contains("userinfo"), "{err}");

        let valid_tls = PushEndpoint {
            url: "tls://127.0.0.1:4222",
            ca_file: Some(missing),
            cert_file: Some(missing),
            key_file: Some(missing),
            creds_file: None,
        };
        let checked = valid_tls.validate(true).unwrap();
        assert!(checked.servers()[0].tls_required());
        assert!(
            checked
                .options("test", Duration::from_secs(1), None)
                .is_err()
        );

        for (case, managed, expected) in [
            (endpoint("tls://127.0.0.1:4222"), false, "no CA certificate"),
            (endpoint("nats://"), false, "empty host"),
            (endpoint("ws://127.0.0.1:4222"), false, "unsupported"),
            (
                endpoint("http://127.0.0.1:4222"),
                false,
                "invalid NATS endpoint",
            ),
            (
                endpoint("nats://127.0.0.1/path"),
                false,
                "path, query, or fragment",
            ),
            (
                endpoint("nats://127.0.0.1:4222/path"),
                false,
                "path, query, or fragment",
            ),
            (
                endpoint("nats://127.0.0.1:4222//"),
                false,
                "path, query, or fragment",
            ),
            (
                endpoint("nats://127.0.0.1?foo=bar"),
                false,
                "path, query, or fragment",
            ),
            (
                endpoint("nats://127.0.0.1:4222?"),
                false,
                "path, query, or fragment",
            ),
            (
                endpoint("nats://127.0.0.1#frag"),
                false,
                "path, query, or fragment",
            ),
            (
                endpoint("127.0.0.1/path"),
                false,
                "path, query, or fragment",
            ),
            (
                PushEndpoint {
                    ca_file: Some(missing),
                    ..endpoint("tls://127.0.0.1:4222")
                },
                true,
                "client certificate",
            ),
            (
                PushEndpoint {
                    ca_file: Some(missing),
                    cert_file: Some(missing),
                    ..endpoint("tls://127.0.0.1:4222")
                },
                true,
                "private key",
            ),
        ] {
            let err = case
                .validate(managed)
                .err()
                .expect("invalid settings accepted");
            assert!(matches!(err, WorkerConfigError::Invalid(_)), "{err:?}");
            assert!(err.to_string().contains(expected), "{err}");
        }
    }

    #[test]
    fn control_and_publisher_consume_equivalent_normalized_endpoints() {
        for (raw, expected) in [
            ("nats://127.0.0.1:4222/", vec![("127.0.0.1", 4222)]),
            ("NATS://127.0.0.1:4222", vec![("127.0.0.1", 4222)]),
            ("127.0.0.1", vec![("127.0.0.1", 4222)]),
            ("nats://[::1]:4222", vec![("::1", 4222)]),
            (
                "nats://127.0.0.1:4222,nats://[::1]:4223",
                vec![("127.0.0.1", 4222), ("::1", 4223)],
            ),
        ] {
            let checked = endpoint(raw).validate(false).unwrap();
            let opts = checked
                .options("test", Duration::from_secs(1), None)
                .unwrap();
            let publisher: Vec<_> = opts
                .endpoints
                .iter()
                .map(|ep| (ep.host.as_str(), ep.port))
                .collect();
            let control: Vec<_> = checked
                .servers()
                .iter()
                .map(|server| {
                    let host = server.host().trim_start_matches('[').trim_end_matches(']');
                    (host, server.port())
                })
                .collect();
            assert_eq!(control, expected, "{raw}");
            assert_eq!(publisher, expected, "{raw}");
        }
    }
}

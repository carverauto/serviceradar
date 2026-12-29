//! Set up a collector's JetStream publisher with the same trust policy as
//! its control connection. Each connection must verify its own broker peer.

use crate::nats::{Guard, PeerGuard};
use jetstream_push::{
    PeerAuthorizer, PushClientOptions,
    worker::{WorkerConfigError, parse_endpoint_specs},
};
use std::{borrow::Cow, path::Path, sync::Arc, time::Duration};

#[derive(Clone, Copy)]
pub struct PushEndpoint<'a> {
    pub url: &'a str,
    pub creds_file: Option<&'a Path>,
    pub ca_file: Option<&'a Path>,
    pub cert_file: Option<&'a Path>,
    pub key_file: Option<&'a Path>,
}

impl PushEndpoint<'_> {
    fn validate_managed_files(&self) -> Result<(&Path, &Path, &Path), WorkerConfigError> {
        let ca = self.ca_file.ok_or_else(|| {
            WorkerConfigError::Invalid("managed NATS TLS requires a CA file".into())
        })?;
        let cert = self.cert_file.ok_or_else(|| {
            WorkerConfigError::Invalid("managed NATS TLS requires a client certificate".into())
        })?;
        let key = self.key_file.ok_or_else(|| {
            WorkerConfigError::Invalid("managed NATS TLS requires a private key".into())
        })?;
        Ok((ca, cert, key))
    }

    pub fn validate(&self, managed_tls: bool) -> Result<(), WorkerConfigError> {
        if managed_tls {
            self.validate_managed_files()?;
        }
        let has_ca = self.ca_file.is_some();
        let tls_required = self.cert_file.is_some() && self.key_file.is_some();
        let normalized: Cow<'_, str> = if has_ca {
            let entries: Vec<_> = self
                .url
                .split(',')
                .map(str::trim)
                .filter(|entry| !entry.is_empty())
                .map(|entry| match entry.strip_prefix("tls://") {
                    Some(rest) => format!("nats://{rest}"),
                    None => entry.to_owned(),
                })
                .collect();
            Cow::Owned(entries.join(","))
        } else {
            Cow::Borrowed(self.url)
        };
        let specs = parse_endpoint_specs(
            &normalized,
            None,
            !has_ca && tls_required,
            false,
            None,
            None,
            None,
            None,
        )?;
        if specs.iter().any(|spec| spec.host.is_empty()) {
            return Err(WorkerConfigError::Invalid(format!(
                "empty host in NATS endpoint {:?}",
                self.url
            )));
        }
        Ok(())
    }

    pub fn options(
        self,
        worker: &str,
        timeout: Duration,
        policy: Option<&Guard>,
    ) -> Result<PushClientOptions, async_nats::Error> {
        self.validate(policy.is_some())?;
        let (tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) = match policy {
            None => (None, None),
            Some(guard) => {
                let (ca, cert, key) = self.validate_managed_files()?;
                let (config, peer) = guard.peer_tls(self.url, ca, cert, key)?;
                (Some(config), Some(Arc::new(peer)))
            }
        };

        let endpoints = parse_endpoint_specs(
            self.url,
            self.creds_file,
            false,
            false,
            self.ca_file,
            self.cert_file,
            self.key_file,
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
    fn validate_rejects_deterministic_endpoint_and_tls_errors_without_reading_files() {
        let missing = Path::new("/synthetic/absent/file.pem");
        let with_ca = PushEndpoint {
            url: "tls://user@127.0.0.1:4222",
            creds_file: Some(missing),
            ca_file: Some(missing),
            cert_file: Some(missing),
            key_file: Some(missing),
        };
        let err = with_ca.validate(true).unwrap_err();
        assert!(matches!(err, WorkerConfigError::Invalid(_)), "{err:?}");
        assert!(err.to_string().contains("userinfo"), "{err}");

        let valid_tls = PushEndpoint {
            url: "tls://127.0.0.1:4222",
            ca_file: Some(missing),
            cert_file: Some(missing),
            key_file: Some(missing),
            creds_file: None,
        };
        assert!(valid_tls.validate(true).is_ok());

        for (case, managed, expected) in [
            (endpoint("tls://127.0.0.1:4222"), false, "no CA certificate"),
            (endpoint("nats://"), false, "empty host"),
            (endpoint("ws://127.0.0.1:4222"), false, "unsupported"),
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
            let err = case.validate(managed).unwrap_err();
            assert!(matches!(err, WorkerConfigError::Invalid(_)), "{err:?}");
            assert!(err.to_string().contains(expected), "{err}");
        }
    }
}

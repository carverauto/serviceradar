//! Set up a collector's JetStream publisher with the same trust policy as
//! its control connection. Each connection must verify its own broker peer.

use crate::nats::{Guard, PeerGuard};
use jetstream_push::{PeerAuthorizer, PushClientOptions, worker::parse_endpoint_specs};
use std::{path::Path, sync::Arc, time::Duration};

pub struct PushEndpoint<'a> {
    pub url: &'a str,
    pub creds_file: Option<&'a Path>,
    pub ca_file: Option<&'a Path>,
    pub cert_file: Option<&'a Path>,
    pub key_file: Option<&'a Path>,
}

impl PushEndpoint<'_> {
    pub fn options(
        self,
        worker: &str,
        timeout: Duration,
        policy: Option<&Guard>,
    ) -> Result<PushClientOptions, async_nats::Error> {
        let (tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) = match policy {
            None => (None, None),
            Some(guard) => {
                let ca = self.ca_file.ok_or("managed NATS TLS requires a CA file")?;
                let cert = self
                    .cert_file
                    .ok_or("managed NATS TLS requires a client certificate")?;
                let key = self
                    .key_file
                    .ok_or("managed NATS TLS requires a private key")?;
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

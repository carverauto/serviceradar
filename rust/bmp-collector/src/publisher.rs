use crate::config::Config;
use crate::encoding;
use crate::model::{PeerEventPayload, RouterEventPayload};
use async_nats::jetstream;
use bytes::Bytes;
use log::{debug, warn};
use prost::Message;
use std::fmt::Write as _;
use stream::ensure_stream;

mod dispatch;
mod stream;
#[cfg(test)]
mod tests;

use anyhow::{Context, Result, anyhow};
use arancini_lib::update::Update;
use async_nats::ConnectOptions;
#[cfg(test)]
use dispatch::PublishBudget;
use dispatch::{PublishDispatcher, stream_missing};
use jetstream_push::{PeerAuthorizer, PushClient, PushClientOptions, worker::parse_endpoint_specs};
use serviceradar_cert_policy::nats::PeerGuard;
use std::future::Future;
use std::net::IpAddr;
use std::path::Path;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::Once;
use std::time::Duration;
#[cfg(test)]
use std::time::Instant;

struct CertPolicyPeer(PeerGuard);

impl PeerAuthorizer for CertPolicyPeer {
    fn ensure_authorized(&self) -> std::result::Result<(), String> {
        self.0.ensure_authorized().map_err(|e| e.to_string())
    }

    fn on_disconnect(&self) {
        self.0.clear_peer();
    }

    fn refresh_policy(&self) {
        self.0.refresh_policy();
    }
}

pub trait BmpEventSender: Send + Sync + 'static {
    fn send_route_update<'a>(
        &'a self,
        update: Update,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>>;

    fn send_peer_event<'a>(
        &'a self,
        router_addr: IpAddr,
        event: PeerEventPayload,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>>;

    fn send_router_event<'a>(
        &'a self,
        router_addr: IpAddr,
        event: RouterEventPayload,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>>;
}

#[derive(Clone)]
pub struct Publisher {
    config: Arc<Config>,
    js: jetstream::Context,
    dispatch: PublishDispatcher,
}

impl Publisher {
    pub async fn connect(config: Arc<Config>) -> Result<Self> {
        ensure_rustls_provider_installed();
        let mut options =
            serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(ConnectOptions::new());

        if let Some(creds_file) = &config.nats_creds_file {
            options = options
                .credentials_file(creds_file)
                .await
                .with_context(|| format!("failed loading NATS creds file {}", creds_file))?;
        }

        let has_tls_material = config.nats_tls_ca_cert_path.is_some()
            || (config.nats_tls_client_cert_path.is_some()
                && config.nats_tls_client_key_path.is_some());

        if config.nats_tls_first {
            options = options.tls_first();
        } else if config.nats_tls_required || has_tls_material {
            options = options.require_tls(true);
        }

        if let Some(path) = &config.nats_tls_ca_cert_path {
            options = options.add_root_certificates(path.clone().into());
        }

        if let Some((cert, key)) = resolved_client_cert_pair(&config) {
            options = options.add_client_certificate(cert.clone().into(), key.clone().into());
        }

        let pair = resolved_client_cert_pair(&config);
        let (client, cert_policy) = serviceradar_cert_policy::nats::connect(
            options,
            &config.nats_url,
            config.nats_cert_policy_file.as_deref().map(Path::new),
            config
                .nats_cert_policy_local_leaf_file
                .as_deref()
                .map(Path::new),
            config.nats_tls_ca_cert_path.as_deref().map(Path::new),
            pair.as_ref().map(|pair| Path::new(&pair.0)),
            pair.as_ref().map(|pair| Path::new(&pair.1)),
        )
        .await
        .map_err(anyhow::Error::from_boxed)?;

        let js = if let Some(domain) = &config.nats_domain {
            jetstream::with_domain(client, domain)
        } else {
            jetstream::new(client)
        };

        ensure_stream(&config, &js).await?;

        let cert_policy = cert_policy.map(Arc::new);
        let (managed_tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) =
            if let Some(guard) = cert_policy.as_deref() {
                let ca = config
                    .nats_tls_ca_cert_path
                    .as_deref()
                    .map(Path::new)
                    .ok_or_else(|| anyhow!("managed NATS TLS requires a CA file"))?;
                let (cert, key) = pair
                    .as_ref()
                    .map(|p| (Path::new(&p.0), Path::new(&p.1)))
                    .ok_or_else(|| anyhow!("managed NATS TLS requires a client cert and key"))?;
                let (tls, peer_guard) = guard
                    .peer_tls(&config.nats_url, ca, cert, key)
                    .map_err(anyhow::Error::from_boxed)?;
                (Some(tls), Some(Arc::new(CertPolicyPeer(peer_guard))))
            } else {
                (None, None)
            };

        let publish_timeout = Duration::from_millis(config.publish_timeout_ms);
        let endpoints = parse_endpoint_specs(
            &config.nats_url,
            config.nats_creds_file.as_deref().map(Path::new),
            config.nats_tls_required,
            config.nats_tls_first,
            config.nats_tls_ca_cert_path.as_deref().map(Path::new),
            pair.as_ref().map(|p| Path::new(&p.0)),
            pair.as_ref().map(|p| Path::new(&p.1)),
            managed_tls,
        )?;
        let push_opts = PushClientOptions::new("bmp-js-push", endpoints, publish_timeout)
            .with_authorizer(authorizer);
        let push = PushClient::connect(push_opts).await?;

        let dispatch = PublishDispatcher::new(
            cert_policy,
            push,
            config.stream_name.as_str(),
            config.nats_domain.as_deref().map(Arc::from),
            publish_timeout,
            config.publish_messages_per_second,
            config.publish_bytes_per_second,
        );

        Ok(Self {
            config,
            js,
            dispatch,
        })
    }

    async fn publish_update(&self, update: &Update) -> Result<()> {
        let subject = subject_for_update(&self.config.subject_prefix, update);
        let payload = encoding::encode(update)?;
        self.publish_bytes(&subject, payload).await?;
        debug!(
            "published arancini update router={} peer={} prefix={}/{} path_id={:?} to {}",
            update.router_addr,
            update.peer_addr,
            update.prefix_addr,
            update.prefix_len,
            update.path_id,
            subject
        );
        Ok(())
    }

    async fn publish_peer_event(
        &self,
        router_addr: IpAddr,
        event: &PeerEventPayload,
    ) -> Result<()> {
        let subject = subject_for_peer_event(
            &self.config.peers_subject_prefix,
            router_addr,
            event.peer_asn,
        );
        let payload = Bytes::from(event.encode_to_vec());
        self.publish_bytes(&subject, payload).await?;
        debug!(
            "published BMP peer event router={} peer={} asn={} state={} to {}",
            event.router_addr, event.peer_addr, event.peer_asn, event.state, subject
        );
        Ok(())
    }

    async fn publish_router_event(
        &self,
        router_addr: IpAddr,
        event: &RouterEventPayload,
    ) -> Result<()> {
        let subject = subject_for_router_event(&self.config.routers_subject_prefix, router_addr);
        let payload = Bytes::from(event.encode_to_vec());
        self.publish_bytes(&subject, payload).await?;
        debug!(
            "published BMP router event router={} state={} event={} to {}",
            event.router_addr, event.state, event.event, subject
        );
        Ok(())
    }

    async fn publish_bytes(&self, subject: &str, payload: Bytes) -> Result<()> {
        let mut msg_id = [0u8; 32];
        self.dispatch.next_msg_id(&mut msg_id);
        match self
            .publish_bytes_once(subject, &msg_id, payload.clone())
            .await
        {
            Ok(()) => Ok(()),
            Err(err) if stream_missing(&err) => {
                warn!(
                    "JetStream stream {} missing while publishing; re-ensuring stream and retrying once",
                    self.config.stream_name
                );
                ensure_stream(&self.config, &self.js).await?;
                self.publish_bytes_once(subject, &msg_id, payload).await
            }
            Err(err) => Err(err),
        }
    }

    async fn publish_bytes_once(
        &self,
        subject: &str,
        msg_id: &[u8; 32],
        payload: Bytes,
    ) -> Result<()> {
        self.dispatch
            .publish_bytes_once(
                subject,
                msg_id,
                payload,
                || {
                    crate::metrics::REJECTED_PUBLISHES
                        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                },
                || {
                    crate::metrics::THROTTLED_PUBLISHES
                        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                },
            )
            .await
    }
}

#[cfg(test)]
impl PublishBudget {
    fn admit(&mut self, bytes: u64, cfg: &Config, now: Instant) -> Result<Duration> {
        self.admit_limits(
            bytes,
            cfg.publish_messages_per_second,
            cfg.publish_bytes_per_second,
            now,
            || {
                crate::metrics::REJECTED_PUBLISHES
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            },
        )
    }
}

fn resolved_client_cert_pair(config: &Config) -> Option<(String, String)> {
    let cert = config.nats_tls_client_cert_path.as_deref()?;
    let key = config.nats_tls_client_key_path.as_deref()?;

    if path_exists(cert) && path_exists(key) {
        return Some((cert.to_string(), key.to_string()));
    }

    let fallback_cert = "/etc/serviceradar/certs/client.pem";
    let fallback_key = "/etc/serviceradar/certs/client-key.pem";
    if path_exists(fallback_cert) && path_exists(fallback_key) {
        warn!(
            "configured NATS client cert/key missing (cert={}, key={}); falling back to cert={} key={}",
            cert, key, fallback_cert, fallback_key
        );
        return Some((fallback_cert.to_string(), fallback_key.to_string()));
    }

    warn!(
        "configured NATS client cert/key missing and fallback cert/key not found (configured cert={}, key={})",
        cert, key
    );
    Some((cert.to_string(), key.to_string()))
}

fn path_exists(path: &str) -> bool {
    Path::new(path).exists()
}

impl BmpEventSender for Publisher {
    fn send_route_update<'a>(
        &'a self,
        update: Update,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move { self.publish_update(&update).await })
    }

    fn send_peer_event<'a>(
        &'a self,
        router_addr: IpAddr,
        event: PeerEventPayload,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move { self.publish_peer_event(router_addr, &event).await })
    }

    fn send_router_event<'a>(
        &'a self,
        router_addr: IpAddr,
        event: RouterEventPayload,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move { self.publish_router_event(router_addr, &event).await })
    }
}

fn subject_for_update(base_subject: &str, update: &Update) -> String {
    let mut subject = subject_for_peer_event(base_subject, update.router_addr, update.peer_asn);
    let (afi, safi) = update.address_family();
    write!(subject, ".{afi}_{safi}").expect("write subject");
    subject
}

fn subject_for_peer_event(base: &str, router: IpAddr, asn: u32) -> String {
    let mut subject = subject_for_router_event(base, router);
    write!(subject, ".{asn}").expect("write subject");
    subject
}

// A router token, a 32-bit ASN and the AFI/SAFI fit in 64 bytes. Append
// directly into the string transferred to NATS, including on the IPv6 path.
fn subject_for_router_event(base: &str, router: IpAddr) -> String {
    let mut subject = String::with_capacity(base.len() + 64);
    subject.push_str(base.trim_end_matches('.'));
    match router.to_canonical() {
        IpAddr::V4(ip) => {
            let [a, b, c, d] = ip.octets();
            write!(subject, ".v4_{a}_{b}_{c}_{d}").expect("write address");
        }
        IpAddr::V6(ip) => {
            subject.push_str(".v6");
            for part in ip.segments() {
                write!(subject, "_{part:x}").expect("write address");
            }
        }
    }
    subject
}

fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

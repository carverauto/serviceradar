use crate::config::Config;
use crate::encoding;
use crate::model::{PeerEventPayload, RouteUpdate, RouterEventPayload};
use async_nats::{Subject, jetstream};
use bytes::Bytes;
use log::{debug, warn};
use prost::Message;
use std::fmt::Write as _;
use stream::ensure_stream;

mod admission;
mod stream;
#[cfg(test)]
mod tests;
use anyhow::{Context, Result};
use arancini_lib::update::Update;
use async_nats::ConnectOptions;
use std::future::Future;
use std::net::IpAddr;
use std::path::Path;
use std::pin::Pin;
use std::sync::Once;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::time::timeout;

pub trait BmpEventSender: Send + Sync + 'static {
    fn send_route_update<'a>(
        &'a self,
        update: crate::model::RouteUpdate,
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
    cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
    config: Arc<Config>,
    js: jetstream::Context,
    budget: Arc<Mutex<PublishBudget>>,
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

        Ok(Self {
            cert_policy: cert_policy.map(Arc::new),
            config,
            js,
            budget: Arc::new(Mutex::new(PublishBudget::default())),
        })
    }

    async fn publish_update(&self, route: &RouteUpdate) -> Result<()> {
        let update = &route.update;
        let subject = subject_for_update(&self.config.subject_prefix, update);
        let payload = encoding::encode(route)?;
        let subject = Subject::from(subject);
        self.publish_bytes(&subject, payload).await?;
        debug!(
            "published arancini update router={} peer={} prefix={}/{} path_id={:?} to {}",
            update.router_addr,
            update.peer_addr,
            update.prefix_addr,
            update.prefix_len,
            route.path_id,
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
        let subject = Subject::from(subject);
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
        let subject = Subject::from(subject);
        self.publish_bytes(&subject, payload).await?;
        debug!(
            "published BMP router event router={} state={} event={} to {}",
            event.router_addr, event.state, event.event, subject
        );
        Ok(())
    }

    async fn publish_bytes(&self, subject: &Subject, payload: Bytes) -> Result<()> {
        match self.publish_bytes_once(subject, &payload).await {
            Ok(()) => Ok(()),
            Err(err) if stream_missing(&err) => {
                warn!(
                    "JetStream stream {} missing while publishing; re-ensuring stream and retrying once",
                    self.config.stream_name
                );
                ensure_stream(&self.config, &self.js).await?;
                self.publish_bytes_once(subject, &payload).await
            }
            Err(err) => Err(err),
        }
    }

    async fn publish_bytes_once(&self, subject: &Subject, payload: &Bytes) -> Result<()> {
        loop {
            let wait = admission::reserve(
                &self.budget,
                payload.len() as u64,
                &self.config,
                Instant::now,
            )?;
            if wait.is_zero() {
                break;
            }
            crate::metrics::THROTTLED_PUBLISHES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            tokio::time::sleep(wait).await;
        }
        if let Some(guard) = &self.cert_policy {
            guard
                .ensure_authorized()
                .map_err(anyhow::Error::from_boxed)?;
        }
        timeout(
            Duration::from_millis(self.config.publish_timeout_ms),
            async {
                let ack = self
                    .js
                    .publish(subject.clone(), payload.clone())
                    .await
                    .with_context(|| format!("failed publishing message to {subject}"))?;
                ack.await?;
                Ok::<(), anyhow::Error>(())
            },
        )
        .await
        .with_context(|| {
            format!(
                "publish timeout for subject {subject} after {}ms",
                self.config.publish_timeout_ms
            )
        })??;

        Ok(())
    }
}

struct PublishBudget {
    since: Instant,
    messages: u64,
    bytes: u64,
}
impl Default for PublishBudget {
    fn default() -> Self {
        Self {
            since: Instant::now(),
            messages: 0,
            bytes: 0,
        }
    }
}
impl PublishBudget {
    fn admit(&mut self, bytes: u64, cfg: &Config, now: Instant) -> Result<Duration> {
        if bytes > cfg.publish_bytes_per_second {
            crate::metrics::REJECTED_PUBLISHES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            anyhow::bail!("BMP update exceeds the serialized byte budget");
        }
        let mut elapsed = now.duration_since(self.since);
        if elapsed >= Duration::from_secs(1) {
            *self = Self {
                since: now,
                messages: 0,
                bytes: 0,
            };
            elapsed = Duration::ZERO;
        }
        if self.messages >= cfg.publish_messages_per_second
            || bytes > cfg.publish_bytes_per_second - self.bytes
        {
            return Ok(Duration::from_secs(1) - elapsed);
        }
        self.messages += 1;
        self.bytes += bytes;
        Ok(Duration::ZERO)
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
        update: RouteUpdate,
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

fn stream_missing(err: &anyhow::Error) -> bool {
    err.chain().any(|cause| {
        cause
            .to_string()
            .contains("no stream found for given subject")
    })
}

fn subject_for_update(base_subject: &str, update: &Update) -> String {
    let mut subject = subject_for_peer_event(base_subject, update.router_addr, update.peer_asn);
    let (afi, safi) = if update.announced {
        (update.attrs.mp_reach_afi, update.attrs.mp_reach_safi)
    } else {
        (update.attrs.mp_unreach_afi, update.attrs.mp_unreach_safi)
    };

    let afi = afi.unwrap_or(match update.prefix_addr {
        IpAddr::V4(_) => 1u16,
        IpAddr::V6(_) => 2u16,
    });
    let safi = safi.unwrap_or(1u8);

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

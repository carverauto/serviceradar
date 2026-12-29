//! NATS TLS configuration and active-connection policy enforcement.

mod transport;

pub use transport::prefer_hybrid_key_exchange;

use crate::{Admission, Store, VerifiedPeer, read_privileged_json};
use async_nats::{Client, ConnectOptions, ServerAddr, ToServerAddrs};
use rustls::ClientConfig;
use serde::Deserialize;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use transport::{build_managed_client_config, connect_managed};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EnforcementStatus {
    Connected,
    /// The enrolled local leaf remains authorized by the last verified snapshot.
    StaleLocal,
    Disconnecting,
    Disconnected,
    /// No disconnect confirmation arrived within the bound. Publishing remains
    /// denied; operators must not interpret this as completed enforcement.
    Unconfirmed,
}

/// Keep this guard beside the client/JetStream context for their whole lifetime.
/// Dropping it stops the policy watcher. Every publish entry point must call
/// ensure_authorized before handing new work to async-nats.
pub struct Guard {
    store: Arc<Store>,
    peer: Arc<Mutex<Option<VerifiedPeer>>>,
    local_leaf: Option<LocalLeafBinding>,
    policy_file: Option<PathBuf>,
    status: watch::Receiver<EnforcementStatus>,
    task: JoinHandle<()>,
}

/// Active-connection certificate policy guard for an independent TLS peer
/// (such as a dedicated `jetstream-push` publishing socket).
pub struct PeerGuard {
    store: Arc<Store>,
    peer: Arc<Mutex<Option<VerifiedPeer>>>,
    policy_file: Option<PathBuf>,
}

impl PeerGuard {
    pub fn ensure_authorized(&self) -> Result<()> {
        let peer = self.peer.lock().map_err(|_| crate::Error::Poisoned)?;
        self.store
            .authorize_peer(peer.as_ref().ok_or(crate::Error::Unavailable)?)?;
        Ok(())
    }

    pub fn clear_peer(&self) {
        if let Ok(mut peer) = self.peer.lock() {
            *peer = None;
        }
    }

    pub fn refresh_policy(&self) {
        if let Some(path) = &self.policy_file
            && let Err(error) = read_privileged_json(path)
                .and_then(|snapshot| self.store.apply(snapshot).map_err(Into::into))
        {
            tracing::debug!(%error, "managed certificate policy update rejected");
        }
    }
}

impl Guard {
    pub fn ensure_authorized(&self) -> Result<()> {
        let peer = self.peer.lock().map_err(|_| crate::Error::Poisoned)?;
        self.store
            .authorize_peer(peer.as_ref().ok_or(crate::Error::Unavailable)?)?;
        if !matches!(
            *self.status.borrow(),
            EnforcementStatus::Connected | EnforcementStatus::StaleLocal
        ) {
            return Err(crate::Error::Unavailable.into());
        }
        Ok(())
    }

    pub fn status(&self) -> EnforcementStatus {
        *self.status.borrow()
    }

    pub fn peer_tls<A: ToServerAddrs>(
        &self,
        addresses: A,
        ca_file: &Path,
        cert_file: &Path,
        key_file: &Path,
    ) -> Result<(Arc<ClientConfig>, PeerGuard)> {
        checked_addresses(addresses, self.local_leaf.as_ref())?;
        let (tls, peer) = build_managed_client_config(
            self.store.clone(),
            self.local_leaf.as_ref(),
            ca_file,
            cert_file,
            key_file,
        )?;
        Ok((
            tls,
            PeerGuard {
                store: self.store.clone(),
                peer,
                policy_file: self.policy_file.clone(),
            },
        ))
    }
}

impl Drop for Guard {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// Uses the caller's connection options when there is no managed policy file.
/// Managed peers require all TLS inputs and an agent-installed policy. Only an
/// explicit privileged local-leaf binding permits its last verified stale policy;
/// the exact endpoint, enrolled server DNS name, full fingerprint, and PKIX still apply.
pub async fn connect<A: ToServerAddrs>(
    options: ConnectOptions,
    addresses: A,
    policy_file: Option<&Path>,
    local_leaf_file: Option<&Path>,
    ca_file: Option<&Path>,
    cert_file: Option<&Path>,
    key_file: Option<&Path>,
) -> Result<(Client, Option<Guard>)> {
    let Some(policy_file) = policy_file else {
        if local_leaf_file.is_some() {
            return Err(crate::Error::InvalidConfig(
                "local leaf binding requires a managed certificate policy file",
            )
            .into());
        }
        return Ok((options.connect(addresses).await?, None));
    };
    let loaded = load_managed_policy(policy_file, local_leaf_file, ca_file, cert_file, key_file)?;
    connect_managed(
        options,
        addresses,
        loaded.policy,
        loaded.ca_file,
        loaded.cert_file,
        loaded.key_file,
    )
    .await
}

/// Use when snapshots arrive over an already authenticated control stream.
/// No file watcher is installed; the caller owns Store::apply updates.
pub async fn connect_with_store<A: ToServerAddrs>(
    options: ConnectOptions,
    addresses: A,
    store: Arc<Store>,
    ca_file: &Path,
    cert_file: &Path,
    key_file: &Path,
) -> Result<(Client, Option<Guard>)> {
    connect_managed(
        options,
        addresses,
        ManagedPolicy {
            store,
            file: None,
            local_leaf: None,
        },
        ca_file,
        cert_file,
        key_file,
    )
    .await
}

pub fn managed_peer_tls<A: ToServerAddrs>(
    addresses: A,
    policy_file: Option<&Path>,
    local_leaf_file: Option<&Path>,
    ca_file: Option<&Path>,
    cert_file: Option<&Path>,
    key_file: Option<&Path>,
) -> Result<Option<(Arc<ClientConfig>, PeerGuard)>> {
    let Some(policy_file) = policy_file else {
        if local_leaf_file.is_some() {
            return Err(crate::Error::InvalidConfig(
                "local leaf binding requires a managed certificate policy file",
            )
            .into());
        }
        return Ok(None);
    };
    let loaded = load_managed_policy(policy_file, local_leaf_file, ca_file, cert_file, key_file)?;
    checked_addresses(addresses, loaded.policy.local_leaf.as_ref())?;
    let (tls, peer) = build_managed_client_config(
        loaded.policy.store.clone(),
        loaded.policy.local_leaf.as_ref(),
        loaded.ca_file,
        loaded.cert_file,
        loaded.key_file,
    )?;
    Ok(Some((
        tls,
        PeerGuard {
            store: loaded.policy.store,
            peer,
            policy_file: loaded.policy.file,
        },
    )))
}

pub fn managed_peer_tls_with_store(
    store: Arc<Store>,
    ca_file: &Path,
    cert_file: &Path,
    key_file: &Path,
) -> Result<(Arc<ClientConfig>, PeerGuard)> {
    let (tls, peer) =
        build_managed_client_config(store.clone(), None, ca_file, cert_file, key_file)?;
    Ok((
        tls,
        PeerGuard {
            store,
            peer,
            policy_file: None,
        },
    ))
}

struct LoadedManagedPolicy<'a> {
    policy: ManagedPolicy,
    ca_file: &'a Path,
    cert_file: &'a Path,
    key_file: &'a Path,
}

fn read_local_leaf_binding(path: &Path) -> Result<LocalLeafBinding> {
    read_privileged_json(path).map_err(|err| {
        if err.is::<serde_json::Error>() {
            crate::Error::InvalidConfig("invalid enrolled local leaf binding").into()
        } else {
            err
        }
    })
}

fn checked_addresses(
    addresses: impl ToServerAddrs,
    local_leaf: Option<&LocalLeafBinding>,
) -> Result<Vec<ServerAddr>> {
    let addresses = addresses.to_server_addrs()?.collect::<Vec<_>>();
    if let Some(binding) = local_leaf {
        binding.validate(&addresses)?;
    }
    Ok(addresses)
}

fn load_managed_policy<'a>(
    policy_file: &Path,
    local_leaf_file: Option<&Path>,
    ca_file: Option<&'a Path>,
    cert_file: Option<&'a Path>,
    key_file: Option<&'a Path>,
) -> Result<LoadedManagedPolicy<'a>> {
    let ca_file = ca_file.ok_or(crate::Error::InvalidConfig(
        "managed NATS TLS requires a CA file",
    ))?;
    let cert_file = cert_file.ok_or(crate::Error::InvalidConfig(
        "managed NATS TLS requires a client certificate",
    ))?;
    let key_file = key_file.ok_or(crate::Error::InvalidConfig(
        "managed NATS TLS requires a private key",
    ))?;
    let local_leaf = local_leaf_file.map(read_local_leaf_binding).transpose()?;
    let store = Arc::new(Store::default());
    if local_leaf.is_some() {
        store.restore_local(read_privileged_json(policy_file)?)?;
    } else {
        store.apply(read_privileged_json(policy_file)?)?;
    }
    Ok(LoadedManagedPolicy {
        policy: ManagedPolicy {
            store,
            file: Some(policy_file.to_owned()),
            local_leaf,
        },
        ca_file,
        cert_file,
        key_file,
    })
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct LocalLeafBinding {
    version: u32,
    endpoint: String,
    server_dns_name: String,
}

impl LocalLeafBinding {
    fn validate(&self, addresses: &[ServerAddr]) -> Result<()> {
        let expected: ServerAddr = self
            .endpoint
            .parse()
            .map_err(|_| crate::Error::InvalidConfig("invalid enrolled local leaf binding"))?;
        let endpoint = expected.clone().into_inner();
        if self.version != 1
            || expected.scheme() != "tls"
            || expected.host().is_empty()
            || expected.port() == 0
            || expected.has_user_pass()
            || !matches!(endpoint.path(), "" | "/")
            || endpoint.query().is_some()
            || endpoint.fragment().is_some()
            || !valid_dns_name(&self.server_dns_name)
            || addresses.len() != 1
        {
            return Err(crate::Error::InvalidConfig("invalid enrolled local leaf binding").into());
        }
        let address = &addresses[0];
        let url = address.clone().into_inner();
        if !matches!(address.scheme(), "tls" | "nats")
            || address.has_user_pass()
            || address.host() != expected.host()
            || address.port() != expected.port()
            || !matches!(url.path(), "" | "/")
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err(crate::Error::InvalidConfig(
                "NATS endpoint differs from enrolled local leaf binding",
            )
            .into());
        }
        Ok(())
    }
}

fn valid_dns_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 253
        && !name.contains("://")
        && !name.contains('/')
        && !name.contains(' ')
        && name.contains('.')
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'-')
}

struct ManagedPolicy {
    store: Arc<Store>,
    file: Option<PathBuf>,
    local_leaf: Option<LocalLeafBinding>,
}

fn restored_enforcement(
    current: EnforcementStatus,
    admission: Admission,
    transport_connected: bool,
) -> Option<EnforcementStatus> {
    if !transport_connected {
        return None;
    }
    let next = match admission {
        Admission::Fresh => EnforcementStatus::Connected,
        Admission::StaleLocal => EnforcementStatus::StaleLocal,
    };
    (current != next).then_some(next)
}

async fn monitor(
    client: Client,
    store: Arc<Store>,
    peer: Arc<Mutex<Option<VerifiedPeer>>>,
    policy_file: Option<PathBuf>,
    status: watch::Sender<EnforcementStatus>,
    mut disconnects: watch::Receiver<u64>,
) {
    let mut interval = tokio::time::interval(Duration::from_millis(250));
    let mut disconnected_for_policy = false;
    loop {
        interval.tick().await;
        // Invalid/missing updates never extend the last accepted snapshot.
        if let Some(path) = &policy_file
            && let Err(error) = read_privileged_json(path)
                .and_then(|snapshot| store.apply(snapshot).map_err(Into::into))
        {
            tracing::debug!(%error, "managed certificate policy update rejected");
        }
        let admission = peer
            .lock()
            .ok()
            .and_then(|peer| peer.clone())
            .ok_or(crate::Error::Unavailable)
            .and_then(|peer| store.authorize_peer(&peer));
        if let Ok(admission) = admission {
            let transport_connected = matches!(
                client.connection_state(),
                async_nats::connection::State::Connected
            );
            let current = *status.borrow();
            if let Some(next) = restored_enforcement(current, admission, transport_connected) {
                status.send_replace(next);
                if matches!(
                    current,
                    EnforcementStatus::Connected | EnforcementStatus::StaleLocal
                ) {
                    tracing::warn!(?next, "local leaf certificate policy freshness changed");
                } else {
                    tracing::warn!(?next, "managed certificate publishing restored");
                }
            }
            disconnected_for_policy = false;
            continue;
        }
        if disconnected_for_policy {
            continue;
        }
        disconnected_for_policy = true;
        status.send_replace(EnforcementStatus::Disconnecting);
        let before = *disconnects.borrow_and_update();
        let disconnected = tokio::time::timeout(Duration::from_secs(2), async {
            client.force_reconnect().await?;
            loop {
                if *disconnects.borrow_and_update() != before {
                    return Ok::<(), Box<dyn std::error::Error + Send + Sync>>(());
                }
                disconnects.changed().await?;
            }
        })
        .await;
        if !matches!(disconnected, Ok(Ok(()))) {
            status.send_replace(EnforcementStatus::Unconfirmed);
            tracing::error!(
                "managed certificate peer disconnect was not confirmed; publishing remains blocked"
            );
        }
    }
}

#[cfg(test)]
pub(crate) mod tests;

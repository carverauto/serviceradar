use crate::model::{
    RouteUpdate, peer_down_payload, peer_up_payload, router_connected_payload,
    router_disconnected_payload,
};
use crate::publisher::BmpEventSender;
use anyhow::{Context, Result};
use arancini_lib::processor::{peer_down_notification, peer_up_notification};
use arancini_lib::sender::UpdateSender;
use arancini_lib::state::{AsyncState, new_state};
use arancini_lib::state_store::memory::MemoryStore;
use arancini_lib::state_store::store::StateStore;
use arancini_lib::update::{Update, UpdateMetadata, decode_updates, map_to_ipv6, new_metadata};
use bgpkit_parser::bmp::messages::{BmpMessageBody, BmpPeerType, BmpPerPeerHeader, RouteMonitoring};
use bgpkit_parser::models::{AttributeValue, BgpMessage};
use bytes::Bytes;
use chrono::Utc;
use log::debug;
use std::collections::HashMap;
use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;
use tokio::sync::Mutex;

mod decode;
#[cfg(test)]
mod tests;
use decode::decode_bmp_message;

const MAX_PREFIXES_PER_ROUTE_MONITORING: usize = 8192;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BmpMessageOutcome {
    Continue,
    Initiated,
    Terminated,
}

/// Wraps arancini-lib's `MemoryStore` and normalizes IPv4 addresses to IPv4-mapped IPv6
/// on every lookup/mutation. `arancini_lib::update::decode_updates` stores route-monitoring
/// keys via `map_to_ipv6`, whereas `peer_up_notification` and `peer_down_notification` pass
/// raw `SocketAddr::ip()` and `peer_addr`, which would otherwise miss IPv4 peers on Peer Down.
#[derive(Clone, Default)]
pub struct NormalizedMemoryStore {
    inner: MemoryStore,
}

impl StateStore for NormalizedMemoryStore {
    fn add_peer(&mut self, router_addr: &std::net::IpAddr, peer_addr: &std::net::IpAddr) {
        self.inner
            .add_peer(&map_to_ipv6(*router_addr), &map_to_ipv6(*peer_addr));
    }

    fn remove_peer(&mut self, router_addr: &std::net::IpAddr, peer_addr: &std::net::IpAddr) {
        self.inner
            .remove_peer(&map_to_ipv6(*router_addr), &map_to_ipv6(*peer_addr));
    }

    fn get_peers(&self) -> Vec<(std::net::IpAddr, std::net::IpAddr)> {
        self.inner.get_peers()
    }

    fn get_updates_by_peer(
        &self,
        router_addr: &std::net::IpAddr,
        peer_addr: &std::net::IpAddr,
    ) -> Vec<arancini_lib::state::TimedPrefix> {
        self.inner
            .get_updates_by_peer(&map_to_ipv6(*router_addr), &map_to_ipv6(*peer_addr))
    }

    fn update(
        &mut self,
        router_addr: &std::net::IpAddr,
        peer_addr: &std::net::IpAddr,
        update: &Update,
    ) -> bool {
        // Arancini's MemoryStore keys only on (prefix, len, post_policy, adj_rib_out),
        // not path/attributes, so always emit announcements to preserve path changes
        // while keeping present-only filtering for withdrawals.
        let changed =
            self.inner
                .update(&map_to_ipv6(*router_addr), &map_to_ipv6(*peer_addr), update);
        update.announced || changed
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct PeerScopeKey {
    peer_type: u8,
    peer_distinguisher: u64,
}

impl PeerScopeKey {
    fn from_header(header: &BmpPerPeerHeader) -> Self {
        let peer_type = match header.peer_type {
            BmpPeerType::Global => 0,
            BmpPeerType::RD => 1,
            BmpPeerType::Local => 2,
            BmpPeerType::LocalRib => 3,
        };
        Self {
            peer_type,
            peer_distinguisher: header.peer_distinguisher,
        }
    }
}

type PathStates<T> = HashMap<Option<u32>, AsyncState<T>>;

/// Partitions per-connection `arancini-lib` route state by BMP `(peer_type, peer_distinguisher)`.
///
/// `arancini-lib`'s `StateStore` keys peers solely by `(router_addr, peer_addr)`, which causes
/// VRF peers sharing an IP address under distinct route distinguishers to collide on synthetic
/// withdraws and peer removal. Giving each `(peer_type, peer_distinguisher)` its own
/// `AsyncState<T>` isolates announcements, explicit withdraws, Peer Down synthetic withdraws,
/// and `peer_up_withdraws_handler` sweeps across VRFs.
pub struct PeerScopedState<T: StateStore> {
    scopes: Arc<Mutex<HashMap<PeerScopeKey, PathStates<T>>>>,
}

impl<T: StateStore> Clone for PeerScopedState<T> {
    fn clone(&self) -> Self {
        Self {
            scopes: Arc::clone(&self.scopes),
        }
    }
}

impl<T: StateStore + Default + Send> Default for PeerScopedState<T> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T: StateStore + Default + Send> PeerScopedState<T> {
    pub fn new() -> Self {
        Self {
            scopes: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    async fn get_or_insert(&self, key: PeerScopeKey, path_id: Option<u32>) -> AsyncState<T> {
        let mut scopes = self.scopes.lock().await;
        scopes
            .entry(key)
            .or_default()
            .entry(path_id)
            .or_insert_with(|| new_state(T::default()))
            .clone()
    }

    async fn get(&self, key: PeerScopeKey, path_id: Option<u32>) -> Option<AsyncState<T>> {
        self.scopes
            .lock()
            .await
            .get(&key)
            .and_then(|paths| paths.get(&path_id))
            .cloned()
    }

    async fn entries_for_scope(&self, key: PeerScopeKey) -> Vec<(Option<u32>, AsyncState<T>)> {
        let mut entries: Vec<_> = self
            .scopes
            .lock()
            .await
            .get(&key)
            .map(|paths| {
                paths
                    .iter()
                    .map(|(&path_id, state)| (path_id, state.clone()))
                    .collect()
            })
            .unwrap_or_default();
        entries.sort_by_key(|(path_id, _)| *path_id);
        entries
    }

    async fn prune_if_empty(&self, key: PeerScopeKey, path_id: Option<u32>, scoped: &AsyncState<T>) {
        let mut scopes = self.scopes.lock().await;
        let remove_scope = if let Some(paths) = scopes.get_mut(&key) {
            if let Some(current) = paths.get(&path_id)
                && Arc::ptr_eq(current, scoped)
                && current.lock().await.store.get_peers().is_empty()
            {
                paths.remove(&path_id);
            }
            paths.is_empty()
        } else {
            false
        };
        if remove_scope {
            scopes.remove(&key);
        }
    }

    #[cfg(test)]
    async fn scope_count(&self) -> usize {
        self.scopes.lock().await.len()
    }
}

#[derive(Clone)]
struct PathTaggingSender<S> {
    inner: S,
    path_id: Option<u32>,
}

impl<S: BmpEventSender + Clone> UpdateSender for PathTaggingSender<S> {
    fn send<'a>(
        &'a self,
        update: Update,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        let path_id = self.path_id;
        Box::pin(async move {
            self.inner
                .send_route_update(RouteUpdate { update, path_id })
                .await
        })
    }
}

pub async fn process_bmp_message<
    T: StateStore + Default + Send,
    S: BmpEventSender + Clone,
>(
    state: Option<PeerScopedState<T>>,
    tx: S,
    socket: SocketAddr,
    connection_id: &str,
    bytes: &mut Bytes,
) -> Result<BmpMessageOutcome> {
    let frame_len = bytes.len();
    debug!("{socket}: received BMP frame: len={frame_len}");
    let message = decode_bmp_message(bytes).with_context(|| {
        format!("{socket}: failed to decode BMP message: frame_len={frame_len}")
    })?;

    let metadata = new_metadata(socket, &message);
    let per_peer_header = message.per_peer_header;

    match message.message_body {
        BmpMessageBody::InitiationMessage(body) => {
            if log::log_enabled!(log::Level::Debug) {
                for tlv in &body.tlvs {
                    debug!("{socket}: InitiationMessage: {}", tlv.info);
                }
            }
            let event = router_connected_payload(socket.ip(), connection_id, Utc::now());
            tx.send_router_event(socket.ip(), event)
                .await
                .with_context(|| format!("{socket}: failed publishing BMP connected event"))?;
            return Ok(BmpMessageOutcome::Initiated);
        }
        BmpMessageBody::PeerUpNotification(body) => {
            let metadata = metadata.clone().ok_or_else(|| {
                anyhow::anyhow!("{socket}: PeerUpNotification: no per-peer header")
            })?;
            let header = per_peer_header.ok_or_else(|| {
                anyhow::anyhow!("{socket}: PeerUpNotification: no per-peer header")
            })?;
            debug!("{socket}: PeerUpNotification: {}", metadata.peer_addr);
            let event = peer_up_payload(
                socket.ip(),
                &header,
                &body.sent_open,
                connection_id,
                Utc::now(),
            );
            tx.send_peer_event(socket.ip(), event)
                .await
                .with_context(|| {
                    format!(
                        "{socket}: failed publishing BMP Peer Up event for peer {}",
                        metadata.peer_addr
                    )
                })?;
            if let Some(scoped) = &state {
                let scope_key = PeerScopeKey::from_header(&header);
                let _ = scoped.get_or_insert(scope_key, None).await;
                for (path_id, peer_state) in scoped.entries_for_scope(scope_key).await {
                    peer_up_notification(
                        Some(peer_state),
                        PathTaggingSender {
                            inner: tx.clone(),
                            path_id,
                        },
                        metadata.clone(),
                        body.clone(),
                    )
                    .await
                    .with_context(|| {
                        format!(
                            "{socket}: PeerUpNotification processing failed for peer {}",
                            metadata.peer_addr
                        )
                    })?;
                }
            }
        }
        BmpMessageBody::RouteMonitoring(body) => {
            let metadata = metadata
                .clone()
                .ok_or_else(|| anyhow::anyhow!("{socket}: RouteMonitoring: no per-peer header"))?;
            let header = per_peer_header
                .ok_or_else(|| anyhow::anyhow!("{socket}: RouteMonitoring: no per-peer header"))?;
            validate_prefix_count(&body.bgp_message)?;
            if !metadata.peer_addr.is_unspecified() {
                let scope_key = PeerScopeKey::from_header(&header);
                let peer_addr = metadata.peer_addr;
                let peer_asn = metadata.peer_asn;
                process_route_monitoring(state.as_ref(), &tx, scope_key, metadata, body)
                    .await
                    .with_context(|| {
                        format!(
                            "{socket}: RouteMonitoring processing failed for peer {} asn {}",
                            peer_addr, peer_asn
                        )
                    })?;
            }
        }
        BmpMessageBody::RouteMirroring(_) => {
            debug!("{socket}: RouteMirroring");
        }
        BmpMessageBody::PeerDownNotification(body) => {
            let metadata = metadata.clone().ok_or_else(|| {
                anyhow::anyhow!("{socket}: PeerDownNotification: no per-peer header")
            })?;
            let header = per_peer_header.ok_or_else(|| {
                anyhow::anyhow!("{socket}: PeerDownNotification: no per-peer header")
            })?;
            let reason = body.reason;
            debug!(
                "{socket}: PeerDownNotification: {}. Reason: {:?}",
                metadata.peer_addr, reason
            );
            // Publish Peer Down before synthetic withdraws so downstream consumers
            // observe the session drop immediately rather than waiting behind a
            // rate-limited full-table withdraw burst.
            let event = peer_down_payload(socket.ip(), &header, reason, connection_id, Utc::now());
            tx.send_peer_event(socket.ip(), event)
                .await
                .with_context(|| {
                    format!(
                        "{socket}: failed publishing BMP Peer Down event for peer {}",
                        metadata.peer_addr
                    )
                })?;
            if let Some(scoped) = &state {
                let scope_key = PeerScopeKey::from_header(&header);
                for (path_id, peer_state) in scoped.entries_for_scope(scope_key).await {
                    peer_down_notification(
                        Some(peer_state.clone()),
                        PathTaggingSender {
                            inner: tx.clone(),
                            path_id,
                        },
                        metadata.clone(),
                        body.clone(),
                    )
                    .await
                    .with_context(|| {
                        format!(
                            "{socket}: PeerDownNotification processing failed for peer {}",
                            metadata.peer_addr
                        )
                    })?;
                    scoped.prune_if_empty(scope_key, path_id, &peer_state).await;
                }
            }
        }
        BmpMessageBody::TerminationMessage(_) => {
            debug!("{socket}: TerminationMessage");
            let event = router_disconnected_payload(socket.ip(), connection_id, Utc::now());
            tx.send_router_event(socket.ip(), event)
                .await
                .with_context(|| format!("{socket}: failed publishing BMP disconnected event"))?;
            return Ok(BmpMessageOutcome::Terminated);
        }
        BmpMessageBody::StatsReport(_) => {
            debug!("{socket}: StatsReport");
        }
    }

    Ok(BmpMessageOutcome::Continue)
}

async fn process_route_monitoring<T: StateStore + Default + Send, S: BmpEventSender>(
    state: Option<&PeerScopedState<T>>,
    tx: &S,
    scope_key: PeerScopeKey,
    metadata: UpdateMetadata,
    body: RouteMonitoring,
) -> Result<()> {
    let updates = decode_route_updates(body, metadata)?;
    for route_update in updates {
        let emit = match state {
            Some(scoped) => apply_route_state(scoped, scope_key, &route_update).await?,
            None => true,
        };
        if emit {
            tx.send_route_update(route_update).await?;
        }
    }
    Ok(())
}

async fn apply_route_state<T: StateStore + Default + Send>(
    scoped: &PeerScopedState<T>,
    scope_key: PeerScopeKey,
    route_update: &RouteUpdate,
) -> Result<bool> {
    let update = &route_update.update;
    let path_id = route_update.path_id;
    if update.announced {
        let peer_state = scoped.get_or_insert(scope_key, path_id).await;
        let mut state_lock = peer_state.lock().await;
        return state_lock.update(&update.router_addr, &update.peer_addr, update);
    }

    let Some(peer_state) = scoped.get(scope_key, path_id).await else {
        return Ok(false);
    };
    let emit = {
        let mut state_lock = peer_state.lock().await;
        let emit = state_lock.update(&update.router_addr, &update.peer_addr, update)?;
        if path_id.is_some()
            && state_lock
                .store
                .get_updates_by_peer(&update.router_addr, &update.peer_addr)
                .is_empty()
        {
            state_lock.remove_peer(&update.router_addr, &update.peer_addr)?;
        }
        emit
    };
    if path_id.is_some() {
        scoped.prune_if_empty(scope_key, path_id, &peer_state).await;
    }
    Ok(emit)
}

fn decode_route_updates(
    body: RouteMonitoring,
    metadata: UpdateMetadata,
) -> Result<Vec<RouteUpdate>> {
    let prefix_paths = extract_prefix_path_ids(&body.bgp_message);
    let updates = decode_updates(body, metadata).unwrap_or_default();
    anyhow::ensure!(
        updates.len() == prefix_paths.len(),
        "decoded route count {} does not match prefix path metadata count {}",
        updates.len(),
        prefix_paths.len()
    );
    updates
        .into_iter()
        .zip(prefix_paths)
        .map(|(update, (addr, len, announced, path_id))| {
            anyhow::ensure!(
                update.prefix_addr == addr
                    && update.prefix_len == len
                    && update.announced == announced,
                "decoded route {}/{} (announced={}) does not align with prefix metadata {}/{} (announced={})",
                update.prefix_addr,
                update.prefix_len,
                update.announced,
                addr,
                len,
                announced
            );
            Ok(RouteUpdate { update, path_id })
        })
        .collect()
}

fn extract_prefix_path_ids(message: &BgpMessage) -> Vec<(IpAddr, u8, bool, Option<u32>)> {
    let BgpMessage::Update(update) = message else {
        return Vec::new();
    };
    let mut entries = Vec::new();
    entries.extend(update.announced_prefixes.iter().map(|p| {
        (
            map_to_ipv6(p.prefix.addr()),
            p.prefix.prefix_len(),
            true,
            p.path_id,
        )
    }));
    entries.extend(update.withdrawn_prefixes.iter().map(|p| {
        (
            map_to_ipv6(p.prefix.addr()),
            p.prefix.prefix_len(),
            false,
            p.path_id,
        )
    }));
    if let Some(nlri) = update.attributes.get_reachable_nlri() {
        entries.extend(nlri.prefixes.iter().map(|p| {
            (
                map_to_ipv6(p.prefix.addr()),
                p.prefix.prefix_len(),
                true,
                p.path_id,
            )
        }));
    }
    if let Some(nlri) = update.attributes.get_unreachable_nlri() {
        entries.extend(nlri.prefixes.iter().map(|p| {
            (
                map_to_ipv6(p.prefix.addr()),
                p.prefix.prefix_len(),
                false,
                p.path_id,
            )
        }));
    }
    entries
}

fn validate_prefix_count(message: &BgpMessage) -> Result<()> {
    if let BgpMessage::Update(update) = message {
        let mut count = update.announced_prefixes.len() + update.withdrawn_prefixes.len();
        for attribute in &update.attributes {
            match attribute {
                AttributeValue::MpReachNlri(nlri) | AttributeValue::MpUnreachNlri(nlri) => {
                    count += nlri.prefixes.len()
                }
                _ => {}
            }
        }
        if count > MAX_PREFIXES_PER_ROUTE_MONITORING {
            crate::metrics::REJECTED_PREFIXES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            anyhow::bail!(
                "BMP route-monitoring prefix count {count} exceeds {MAX_PREFIXES_PER_ROUTE_MONITORING}"
            );
        }
    }
    Ok(())
}

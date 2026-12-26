use crate::model::{
    peer_down_payload, peer_up_payload, router_connected_payload, router_disconnected_payload,
};
use crate::publisher::BmpEventSender;
use anyhow::{Context, Result};
use arancini_lib::processor::{peer_down_notification, peer_up_notification, route_monitoring};
use arancini_lib::sender::UpdateSender;
use arancini_lib::state::{AsyncState, new_state};
use arancini_lib::state_store::memory::MemoryStore;
use arancini_lib::state_store::store::StateStore;
use arancini_lib::update::{Update, map_to_ipv6, new_metadata};
use bgpkit_parser::bgp::messages::parse_bgp_message;
use bgpkit_parser::bmp::messages::{
    BmpMessage, BmpMessageBody, BmpMsgType, BmpPeerType, BmpPerPeerHeader, PeerUpNotification,
    PeerUpNotificationTlv, PeerUpTlvType, RouteMonitoring, parse_bmp_common_header,
    parse_initiation_message, parse_peer_down_notification, parse_per_peer_header,
    parse_route_mirroring, parse_stats_report, parse_termination_message,
};
use bgpkit_parser::models::{Afi, Asn, AsnLength, AttributeValue, BgpMessage, BgpOpenMessage};
use bytes::Bytes;
use chrono::Utc;
use log::debug;
use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::sync::Mutex;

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

/// Partitions per-connection `arancini-lib` route state by BMP `(peer_type, peer_distinguisher)`.
///
/// `arancini-lib`'s `StateStore` keys peers solely by `(router_addr, peer_addr)`, which causes
/// VRF peers sharing an IP address under distinct route distinguishers to collide on synthetic
/// withdraws and peer removal. Giving each `(peer_type, peer_distinguisher)` its own
/// `AsyncState<T>` isolates announcements, explicit withdraws, Peer Down synthetic withdraws,
/// and `peer_up_withdraws_handler` sweeps across VRFs.
pub struct PeerScopedState<T: StateStore> {
    scopes: Arc<Mutex<HashMap<PeerScopeKey, AsyncState<T>>>>,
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

    async fn get_or_insert(&self, key: PeerScopeKey) -> AsyncState<T> {
        let mut scopes = self.scopes.lock().await;
        scopes
            .entry(key)
            .or_insert_with(|| new_state(T::default()))
            .clone()
    }

    async fn get(&self, key: PeerScopeKey) -> Option<AsyncState<T>> {
        self.scopes.lock().await.get(&key).cloned()
    }

    async fn prune_if_empty(&self, key: PeerScopeKey, scoped: &AsyncState<T>) {
        let mut scopes = self.scopes.lock().await;
        if let Some(current) = scopes.get(&key)
            && Arc::ptr_eq(current, scoped)
            && current.lock().await.store.get_peers().is_empty()
        {
            scopes.remove(&key);
        }
    }

    #[cfg(test)]
    async fn scope_count(&self) -> usize {
        self.scopes.lock().await.len()
    }
}

pub async fn process_bmp_message<
    T: StateStore + Default + Send,
    S: UpdateSender + BmpEventSender,
>(
    state: Option<PeerScopedState<T>>,
    tx: S,
    socket: SocketAddr,
    connection_id: &str,
    bytes: &mut Bytes,
) -> Result<BmpMessageOutcome> {
    let raw_frame = bytes.clone();
    debug!(
        "{socket}: received BMP frame: len={} hex={}",
        raw_frame.len(),
        frame_hex_for_log(&raw_frame)
    );
    let message = decode_bmp_message(bytes).with_context(|| {
        format!(
            "{socket}: failed to decode BMP message: frame_len={}",
            raw_frame.len()
        )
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
            let scope_key = PeerScopeKey::from_header(&header);
            let scoped_state = match &state {
                Some(scoped) => Some(scoped.get_or_insert(scope_key).await),
                None => None,
            };
            peer_up_notification(scoped_state, tx, metadata.clone(), body)
                .await
                .with_context(|| {
                    format!(
                        "{socket}: PeerUpNotification processing failed for peer {}",
                        metadata.peer_addr
                    )
                })?;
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
                let scoped_state = match &state {
                    Some(scoped) => Some(scoped.get_or_insert(scope_key).await),
                    None => None,
                };
                route_monitoring(scoped_state, tx, metadata.clone(), body)
                    .await
                    .with_context(|| {
                        format!(
                            "{socket}: RouteMonitoring processing failed for peer {} asn {}",
                            metadata.peer_addr, metadata.peer_asn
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
            let scope_key = PeerScopeKey::from_header(&header);
            let scoped_state = match &state {
                Some(scoped) => scoped.get(scope_key).await,
                None => None,
            };
            peer_down_notification(scoped_state.clone(), tx, metadata.clone(), body)
                .await
                .with_context(|| {
                    format!(
                        "{socket}: PeerDownNotification processing failed for peer {}",
                        metadata.peer_addr
                    )
                })?;
            if let (Some(scoped), Some(peer_state)) = (&state, &scoped_state) {
                scoped.prune_if_empty(scope_key, peer_state).await;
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

fn frame_hex_for_log(frame: &Bytes) -> String {
    const MAX_BYTES_TO_LOG: usize = 512;
    if frame.len() <= MAX_BYTES_TO_LOG {
        return hex::encode(frame);
    }

    let head = hex::encode(&frame[..MAX_BYTES_TO_LOG / 2]);
    let tail = hex::encode(&frame[frame.len() - (MAX_BYTES_TO_LOG / 2)..]);
    format!("{head}...{tail}")
}

fn decode_bmp_message(bytes: &mut Bytes) -> Result<BmpMessage> {
    let common_header = parse_bmp_common_header(bytes)?;
    let msg_len = common_header.msg_len as usize;
    if msg_len < 6 {
        anyhow::bail!("corrupted BMP message: invalid message length {msg_len}");
    }

    let content_length = msg_len - 6;
    if bytes.len() < content_length {
        anyhow::bail!(
            "truncated BMP message: expected {content_length} bytes, found {}",
            bytes.len()
        );
    }
    let mut content = bytes.split_to(content_length);

    match common_header.msg_type {
        BmpMsgType::RouteMonitoring => {
            let per_peer_header = parse_per_peer_header(&mut content)?;
            let msg = parse_route_monitoring_with_add_path_retry(
                &mut content,
                &per_peer_header.asn_length(),
            )?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: Some(per_peer_header),
                message_body: BmpMessageBody::RouteMonitoring(msg),
            })
        }
        BmpMsgType::RouteMirroringMessage => {
            let per_peer_header = parse_per_peer_header(&mut content)?;
            let msg = parse_route_mirroring(
                &mut content,
                &per_peer_header.asn_length(),
                Some(&per_peer_header.peer_type),
            )?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: Some(per_peer_header),
                message_body: BmpMessageBody::RouteMirroring(msg),
            })
        }
        BmpMsgType::StatisticsReport => {
            let per_peer_header = parse_per_peer_header(&mut content)?;
            let msg = parse_stats_report(&mut content)?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: Some(per_peer_header),
                message_body: BmpMessageBody::StatsReport(msg),
            })
        }
        BmpMsgType::PeerDownNotification => {
            let per_peer_header = parse_per_peer_header(&mut content)?;
            let msg = parse_peer_down_notification(&mut content)?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: Some(per_peer_header),
                message_body: BmpMessageBody::PeerDownNotification(msg),
            })
        }
        BmpMsgType::PeerUpNotification => {
            let per_peer_header = parse_per_peer_header(&mut content)?;
            let msg = parse_peer_up_notification_lenient(
                &mut content,
                &per_peer_header.afi(),
                &per_peer_header.asn_length(),
            )?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: Some(per_peer_header),
                message_body: BmpMessageBody::PeerUpNotification(msg),
            })
        }
        BmpMsgType::InitiationMessage => {
            let msg = parse_initiation_message(&mut content)?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: None,
                message_body: BmpMessageBody::InitiationMessage(msg),
            })
        }
        BmpMsgType::TerminationMessage => {
            let msg = parse_termination_message(&mut content)?;
            Ok(BmpMessage {
                common_header,
                per_peer_header: None,
                message_body: BmpMessageBody::TerminationMessage(msg),
            })
        }
    }
}

fn parse_route_monitoring_with_add_path_retry(
    data: &mut Bytes,
    asn_len: &bgpkit_parser::models::AsnLength,
) -> Result<RouteMonitoring> {
    let mut without_add_path = data.clone();
    match parse_bgp_message(&mut without_add_path, false, asn_len) {
        Ok(bgp_message) => {
            *data = without_add_path;
            Ok(RouteMonitoring {
                bgp_message,
                tlvs: Vec::new(),
            })
        }
        Err(primary_err) => {
            let mut with_add_path = data.clone();
            match parse_bgp_message(&mut with_add_path, true, asn_len) {
                Ok(bgp_message) => {
                    *data = with_add_path;
                    debug!("route-monitoring Add-Path retry succeeded after: {primary_err}");
                    Ok(RouteMonitoring {
                        bgp_message,
                        tlvs: Vec::new(),
                    })
                }
                Err(retry_err) => Err(anyhow::anyhow!(
                    "failed to parse route-monitoring update without Add-Path ({primary_err}) or with Add-Path ({retry_err})"
                )),
            }
        }
    }
}

fn parse_peer_up_notification_lenient(
    data: &mut Bytes,
    afi: &Afi,
    asn_len: &AsnLength,
) -> Result<PeerUpNotification> {
    let local_addr = match afi {
        Afi::Ipv4 => {
            if data.len() < 16 {
                anyhow::bail!("peer-up notification missing IPv4 local address");
            }
            std::net::IpAddr::V4(Ipv4Addr::new(data[12], data[13], data[14], data[15]))
        }
        Afi::Ipv6 => {
            if data.len() < 16 {
                anyhow::bail!("peer-up notification missing IPv6 local address");
            }
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&data[..16]);
            std::net::IpAddr::V6(octets.into())
        }
        Afi::LinkState | Afi::L2vpn => {
            if data.len() < 16 {
                anyhow::bail!("peer-up notification missing non-IP local address bytes");
            }
            std::net::IpAddr::V4(Ipv4Addr::UNSPECIFIED)
        }
    };
    let _ = data.split_to(16);

    if data.len() < 4 {
        anyhow::bail!("peer-up notification missing local/remote ports");
    }
    let local_port = u16::from_be_bytes([data[0], data[1]]);
    let remote_port = u16::from_be_bytes([data[2], data[3]]);
    let _ = data.split_to(4);

    let sent_open = parse_bgp_open_with_fallback(data, asn_len, false)?;
    let received_open = parse_bgp_open_with_fallback(data, asn_len, true)?;
    let tlvs = parse_peer_up_tlvs(data);

    Ok(PeerUpNotification {
        local_addr,
        local_port,
        remote_port,
        sent_open,
        received_open,
        tlvs,
    })
}

fn parse_bgp_open_with_fallback(
    data: &mut Bytes,
    asn_len: &AsnLength,
    consume_all_on_failure: bool,
) -> Result<BgpMessage> {
    let original = data.clone();
    match parse_bgp_message_with_declared_length(data, false, asn_len) {
        Ok(message) => Ok(message),
        Err(err) => {
            *data = original.clone();
            let consume_len = fallback_bgp_open_consume_len(&original, consume_all_on_failure)?;
            let message = parse_bgp_open_placeholder(data, consume_len).with_context(|| {
                format!("failed recovering malformed peer-up OPEN after strict parse error: {err}")
            })?;
            debug!(
                "peer-up OPEN fallback consumed {consume_len} bytes after strict parse error: {err}"
            );
            Ok(message)
        }
    }
}

fn fallback_bgp_open_consume_len(data: &Bytes, consume_all_on_failure: bool) -> Result<usize> {
    const BGP_MESSAGE_MIN_LEN: usize = 19;
    const BGP_OPEN_MIN_LEN: usize = 29;
    const BGP_MESSAGE_MAX_LEN: usize = 4096;

    if consume_all_on_failure {
        return Ok(data.len());
    }

    let declared_len = declared_bgp_message_length(data)?;
    let clamped_len = declared_len.clamp(BGP_MESSAGE_MIN_LEN, BGP_MESSAGE_MAX_LEN);
    let available_len = clamped_len.min(data.len());

    if data.len() >= BGP_OPEN_MIN_LEN {
        Ok(available_len.max(BGP_OPEN_MIN_LEN))
    } else {
        Ok(available_len)
    }
}

fn parse_bgp_message_with_declared_length(
    data: &mut Bytes,
    add_path: bool,
    asn_len: &AsnLength,
) -> Result<BgpMessage> {
    let length = declared_bgp_message_length(data)?;
    if data.len() < length {
        anyhow::bail!(
            "BGP message declares length {length} but only {} bytes remain",
            data.len()
        );
    }
    let mut bgp_data = data.split_to(length);
    Ok(parse_bgp_message(&mut bgp_data, add_path, asn_len)?)
}

fn declared_bgp_message_length(data: &Bytes) -> Result<usize> {
    if data.len() < 18 {
        anyhow::bail!("BGP message missing common header");
    }
    Ok(u16::from_be_bytes([data[16], data[17]]) as usize)
}

fn parse_bgp_open_placeholder(data: &mut Bytes, consume_len: usize) -> Result<BgpMessage> {
    if data.len() < consume_len {
        anyhow::bail!(
            "cannot recover peer-up OPEN: requested {consume_len} bytes with only {} available",
            data.len()
        );
    }

    let mut raw = data.split_to(consume_len);
    if raw.len() < 29 {
        anyhow::bail!(
            "peer-up OPEN too short for placeholder parse: {}",
            raw.len()
        );
    }

    let _marker = raw.split_to(16);
    let _length = raw.split_to(2);
    let msg_type = raw[0];
    let _ = raw.split_to(1);
    if msg_type != 1 {
        anyhow::bail!("peer-up placeholder expected OPEN message type, found {msg_type}");
    }

    if raw.len() < 10 {
        anyhow::bail!(
            "peer-up OPEN body too short for placeholder parse: {}",
            raw.len()
        );
    }

    let version = raw[0];
    let asn = u16::from_be_bytes([raw[1], raw[2]]);
    let hold_time = u16::from_be_bytes([raw[3], raw[4]]);
    let bgp_identifier = Ipv4Addr::new(raw[5], raw[6], raw[7], raw[8]);

    Ok(BgpMessage::Open(BgpOpenMessage {
        version,
        asn: Asn::new_16bit(asn),
        hold_time,
        bgp_identifier,
        extended_length: false,
        opt_params: Vec::new(),
    }))
}

fn parse_peer_up_tlvs(data: &mut Bytes) -> Vec<PeerUpNotificationTlv> {
    let mut tlvs = Vec::new();

    while data.len() >= 4 {
        let info_type_raw = u16::from_be_bytes([data[0], data[1]]);
        let info_len = u16::from_be_bytes([data[2], data[3]]) as usize;
        if data.len() < 4 + info_len {
            break;
        }

        let info_type = PeerUpTlvType::from(info_type_raw);

        let info_value = String::from_utf8_lossy(&data[4..4 + info_len]).to_string();
        let _ = data.split_to(4 + info_len);
        tlvs.push(PeerUpNotificationTlv {
            info_type,
            info_len: info_len as u16,
            info_value,
        });
    }

    tlvs
}

#[cfg(test)]
mod tests {
    use super::*;

    // Invented frames assembled from BMP/BGP field layouts, never a capture.
    fn route_frame_for_peer(
        peer_type: u8,
        distinguisher: u64,
        peer_ip: [u8; 4],
        peer_asn: u32,
        announced: &[u8],
        withdrawn: &[u8],
        attributes: &[u8],
    ) -> Bytes {
        let mut bgp = vec![255; 16];
        bgp.extend_from_slice(
            &((23 + announced.len() + withdrawn.len() + attributes.len()) as u16).to_be_bytes(),
        );
        bgp.push(2);
        bgp.extend_from_slice(&(withdrawn.len() as u16).to_be_bytes());
        bgp.extend_from_slice(withdrawn);
        bgp.extend_from_slice(&(attributes.len() as u16).to_be_bytes());
        bgp.extend_from_slice(attributes);
        bgp.extend_from_slice(announced);
        let peer = per_peer_header_bytes(
            peer_type,
            distinguisher,
            peer_ip,
            peer_asn,
            peer_ip,
            1_893_456_000,
        );
        let mut frame = vec![3];
        frame.extend_from_slice(&((6 + peer.len() + bgp.len()) as u32).to_be_bytes());
        frame.push(0);
        frame.extend_from_slice(&peer);
        frame.extend_from_slice(&bgp);
        Bytes::from(frame)
    }

    fn route_frame(announced: &[u8], withdrawn: &[u8], attributes: &[u8]) -> Bytes {
        route_frame_for_peer(
            0,
            0,
            [192, 0, 2, 2],
            64512,
            announced,
            withdrawn,
            attributes,
        )
    }

    fn mp_attribute(kind: u8, count: usize) -> Vec<u8> {
        let mut body = vec![0, 2, 1]; // IPv6 unicast.
        if kind == 14 {
            body.push(16);
            body.extend_from_slice(&[0x20, 1, 0xd, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
            body.push(0);
        }
        body.extend_from_slice(&[32, 0x20, 1, 0xd, 0xb8].repeat(count));
        let mut attribute = vec![0x90, kind];
        attribute.extend_from_slice(&(body.len() as u16).to_be_bytes());
        attribute.extend_from_slice(&body);
        attribute
    }

    #[derive(Clone)]
    struct TestSink {
        updates: tokio::sync::mpsc::Sender<arancini_lib::update::Update>,
        peers: tokio::sync::mpsc::Sender<(std::net::IpAddr, crate::model::PeerEventPayload)>,
        routers: tokio::sync::mpsc::Sender<(std::net::IpAddr, crate::model::RouterEventPayload)>,
        order: tokio::sync::mpsc::UnboundedSender<String>,
    }

    impl UpdateSender for TestSink {
        fn send<'a>(
            &'a self,
            update: arancini_lib::update::Update,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<()>> + Send + 'a>> {
            Box::pin(async move {
                let kind = if update.synthetic {
                    "update:synthetic_withdraw"
                } else if update.announced {
                    "update:announce"
                } else {
                    "update:withdraw"
                };
                self.updates
                    .send(update)
                    .await
                    .map_err(|err| anyhow::anyhow!("{err}"))?;
                let _ = self.order.send(kind.to_string());
                Ok(())
            })
        }
    }

    impl BmpEventSender for TestSink {
        fn send_peer_event<'a>(
            &'a self,
            router_addr: std::net::IpAddr,
            event: crate::model::PeerEventPayload,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<()>> + Send + 'a>> {
            Box::pin(async move {
                let kind = format!("peer:{}", event.state);
                self.peers
                    .send((router_addr, event))
                    .await
                    .map_err(|err| anyhow::anyhow!("{err}"))?;
                let _ = self.order.send(kind);
                Ok(())
            })
        }

        fn send_router_event<'a>(
            &'a self,
            router_addr: std::net::IpAddr,
            event: crate::model::RouterEventPayload,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<()>> + Send + 'a>> {
            Box::pin(async move {
                let kind = format!("router:{}", event.event);
                self.routers
                    .send((router_addr, event))
                    .await
                    .map_err(|err| anyhow::anyhow!("{err}"))?;
                let _ = self.order.send(kind);
                Ok(())
            })
        }
    }

    struct TestReceivers {
        updates: tokio::sync::mpsc::Receiver<arancini_lib::update::Update>,
        peers: tokio::sync::mpsc::Receiver<(std::net::IpAddr, crate::model::PeerEventPayload)>,
        routers: tokio::sync::mpsc::Receiver<(std::net::IpAddr, crate::model::RouterEventPayload)>,
        order: tokio::sync::mpsc::UnboundedReceiver<String>,
    }

    fn test_sink(update_cap: usize) -> (TestSink, TestReceivers) {
        let (updates_tx, updates_rx) = tokio::sync::mpsc::channel(update_cap);
        let (peers_tx, peers_rx) = tokio::sync::mpsc::channel(32);
        let (routers_tx, routers_rx) = tokio::sync::mpsc::channel(32);
        let (order_tx, order_rx) = tokio::sync::mpsc::unbounded_channel();
        (
            TestSink {
                updates: updates_tx,
                peers: peers_tx,
                routers: routers_tx,
                order: order_tx,
            },
            TestReceivers {
                updates: updates_rx,
                peers: peers_rx,
                routers: routers_rx,
                order: order_rx,
            },
        )
    }

    fn as_path_attr(asns: &[u32]) -> Vec<u8> {
        let mut value = vec![2, asns.len() as u8];
        for asn in asns {
            value.extend_from_slice(&asn.to_be_bytes());
        }
        let mut attr = vec![0x40, 2, value.len() as u8];
        attr.extend_from_slice(&value);
        attr
    }

    fn bgp_open_bytes(header_asn: u16, four_byte_asn: Option<u32>, bgp_id: [u8; 4]) -> Vec<u8> {
        let mut opt_params = Vec::new();
        if let Some(asn4) = four_byte_asn {
            // Optional Parameter type=2 (Capabilities), len=6: cap code=65 (4-octet AS), len=4, asn
            opt_params.extend_from_slice(&[2, 6, 65, 4]);
            opt_params.extend_from_slice(&asn4.to_be_bytes());
        }
        let mut msg = vec![255; 16];
        let total_len = (29 + opt_params.len()) as u16;
        msg.extend_from_slice(&total_len.to_be_bytes());
        msg.push(1); // OPEN
        msg.push(4); // BGP-4
        msg.extend_from_slice(&header_asn.to_be_bytes());
        msg.extend_from_slice(&90u16.to_be_bytes()); // hold time
        msg.extend_from_slice(&bgp_id);
        msg.push(opt_params.len() as u8);
        msg.extend_from_slice(&opt_params);
        msg
    }

    fn per_peer_header_bytes(
        peer_type: u8,
        distinguisher: u64,
        peer_ip: [u8; 4],
        peer_asn: u32,
        peer_bgp_id: [u8; 4],
        timestamp_secs: u32,
    ) -> Vec<u8> {
        let mut peer = vec![0; 42];
        peer[0] = peer_type;
        peer[2..10].copy_from_slice(&distinguisher.to_be_bytes());
        peer[22..26].copy_from_slice(&peer_ip);
        peer[26..30].copy_from_slice(&peer_asn.to_be_bytes());
        peer[30..34].copy_from_slice(&peer_bgp_id);
        peer[34..38].copy_from_slice(&timestamp_secs.to_be_bytes());
        peer
    }

    fn peer_up_frame(
        peer_type: u8,
        distinguisher: u64,
        peer_ip: [u8; 4],
        peer_asn: u32,
        sent_open: &[u8],
        received_open: &[u8],
    ) -> Bytes {
        let peer = per_peer_header_bytes(
            peer_type,
            distinguisher,
            peer_ip,
            peer_asn,
            peer_ip,
            1_893_456_000,
        );
        let mut body = vec![0; 20];
        body[12..16].copy_from_slice(&[192, 0, 2, 1]); // local_addr
        body[16..18].copy_from_slice(&17900u16.to_be_bytes());
        body[18..20].copy_from_slice(&179u16.to_be_bytes());
        body.extend_from_slice(sent_open);
        body.extend_from_slice(received_open);

        let mut frame = vec![3];
        frame.extend_from_slice(&((6 + peer.len() + body.len()) as u32).to_be_bytes());
        frame.push(3); // Peer Up
        frame.extend_from_slice(&peer);
        frame.extend_from_slice(&body);
        Bytes::from(frame)
    }

    fn peer_down_frame(
        peer_type: u8,
        distinguisher: u64,
        peer_ip: [u8; 4],
        peer_asn: u32,
        reason: u8,
    ) -> Bytes {
        let peer = per_peer_header_bytes(
            peer_type,
            distinguisher,
            peer_ip,
            peer_asn,
            peer_ip,
            1_893_456_010,
        );
        let mut frame = vec![3];
        frame.extend_from_slice(&((6 + peer.len() + 1) as u32).to_be_bytes());
        frame.push(2); // Peer Down
        frame.extend_from_slice(&peer);
        frame.push(reason);
        Bytes::from(frame)
    }

    #[tokio::test]
    async fn rejects_combined_nlri_before_sending_and_preserves_valid_controls() {
        use arancini_lib::state_store::memory::MemoryStore;
        let socket = "192.0.2.1:11019".parse().unwrap();
        let prefix = [24, 192, 0, 2];
        let (tx, mut rx_all) = test_sink(8193);
        let rx = &mut rx_all.updates;
        let mut exact = route_frame(&prefix.repeat(8192), &[], &[]);
        process_bmp_message::<MemoryStore, _>(None, tx.clone(), socket, "conn-test", &mut exact)
            .await
            .unwrap();
        for _ in 0..8192 {
            let update = rx.try_recv().unwrap();
            assert!(update.announced);
            assert_eq!(update.prefix_len, 24);
            assert_eq!(
                update.prefix_addr,
                "::ffff:192.0.2.0".parse::<std::net::IpAddr>().unwrap()
            );
        }
        assert!(rx.try_recv().is_err());
        let mut path_prefixes = Vec::new();
        for id in 0..8193u32 {
            // Small path IDs keep the leading zero byte so the strict parse
            // engages Add-Path decoding and yields 8193 prefixes for the bound
            // to reject. High IDs fail strict decoding and degrade to zero
            // prefixes under treat-as-withdraw, which the bound accepts.
            path_prefixes.extend_from_slice(&id.to_be_bytes());
            path_prefixes.push(0); // Synthetic default route with Add-Path.
        }
        let mut duplicate_mp = mp_attribute(14, 4096);
        duplicate_mp.extend_from_slice(&mp_attribute(15, 4097));
        let oversized = [
            route_frame(&prefix.repeat(8193), &[], &[]),
            route_frame(&prefix.repeat(4096), &prefix.repeat(4097), &[]),
            route_frame(&[], &[], &duplicate_mp),
            route_frame(
                &[],
                &[],
                &[mp_attribute(14, 4096), mp_attribute(14, 4097)].concat(),
            ),
            route_frame(&path_prefixes, &[], &[]),
        ];
        for mut frame in oversized {
            let error = process_bmp_message::<MemoryStore, _>(
                None,
                tx.clone(),
                socket,
                "conn-test",
                &mut frame,
            )
            .await
            .unwrap_err();
            assert!(
                error.to_string().contains("prefix count"),
                "wrong rejection: {error:#}"
            );
            assert!(
                rx.try_recv().is_err(),
                "oversized message partially published"
            );
        }
        let mut mp = mp_attribute(14, 1);
        mp.extend_from_slice(&mp_attribute(15, 1));
        let mut valid = route_frame(&prefix, &prefix, &mp);
        process_bmp_message::<MemoryStore, _>(None, tx, socket, "conn-test", &mut valid)
            .await
            .unwrap();
        let mut directions = Vec::new();
        for _ in 0..4 {
            directions.push(rx.try_recv().unwrap().announced);
        }
        assert_eq!(directions, [true, false, true, false]);
        assert!(rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn memory_store_tracks_peer_routes_and_emits_peer_up_down_and_synthetic_withdraws() {
        let socket = "192.0.2.1:11019".parse().unwrap();
        let state = Some(PeerScopedState::<NormalizedMemoryStore>::new());
        let (tx, mut rx_all) = test_sink(32);

        let mut init = Bytes::from(vec![3, 0, 0, 0, 6, 4]);
        let outcome = process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut init)
            .await
            .unwrap();
        assert_eq!(outcome, BmpMessageOutcome::Initiated);
        let (_, connected) = rx_all.routers.try_recv().unwrap();
        assert_eq!(connected.router_addr, "192.0.2.1");
        assert_eq!(connected.state, "connected");
        assert_eq!(connected.event, "connected");
        assert_eq!(connected.connection_id, "conn-1");

        // Peer Up with 4-octet local ASN capability (AS_TRANS=23456 in 2-byte header).
        let sent_open = bgp_open_bytes(23_456, Some(4_200_000_001), [192, 0, 2, 1]);
        let recv_open = bgp_open_bytes(64_512, None, [192, 0, 2, 2]);
        let mut peer_up = peer_up_frame(
            1,
            0x0000_fc00_0000_0064,
            [192, 0, 2, 2],
            64_512,
            &sent_open,
            &recv_open,
        );
        let outcome =
            process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut peer_up)
                .await
                .unwrap();
        assert_eq!(outcome, BmpMessageOutcome::Continue);

        let (_, up_event) = rx_all.peers.try_recv().unwrap();
        assert_eq!(up_event.router_addr, "192.0.2.1");
        assert_eq!(up_event.peer_type, "rd");
        assert_eq!(
            up_event.peer_distinguisher,
            0x0000_fc00_0000_0064u64.to_string()
        );
        assert_eq!(up_event.peer_addr, "192.0.2.2");
        assert_eq!(up_event.peer_bgp_id, "192.0.2.2");
        assert_eq!(up_event.peer_asn, 64_512);
        assert_eq!(up_event.local_asn, Some(4_200_000_001));
        assert_eq!(up_event.state, "up");
        assert_eq!(up_event.reason_code, None);
        assert_eq!(up_event.connection_id, "conn-1");

        // Announce one prefix while peer is up so MemoryStore tracks it under the same RD.
        let mut route = route_frame_for_peer(
            1,
            0x0000_fc00_0000_0064,
            [192, 0, 2, 2],
            64_512,
            &[24, 198, 51, 100],
            &[],
            &[],
        );
        process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut route)
            .await
            .unwrap();
        let announced = rx_all.updates.try_recv().unwrap();
        assert!(announced.announced);
        assert!(!announced.synthetic);

        // Peer Down publishes the peer-down event before synthetic withdraws.
        while rx_all.order.try_recv().is_ok() {}
        let mut peer_down = peer_down_frame(1, 0x0000_fc00_0000_0064, [192, 0, 2, 2], 64_512, 4);
        process_bmp_message(state.clone(), tx.clone(), socket, "conn-1", &mut peer_down)
            .await
            .unwrap();

        assert_eq!(rx_all.order.try_recv().unwrap(), "peer:down");
        assert_eq!(
            rx_all.order.try_recv().unwrap(),
            "update:synthetic_withdraw"
        );
        assert!(rx_all.order.try_recv().is_err());

        let withdraw = rx_all.updates.try_recv().unwrap();
        assert!(!withdraw.announced);
        assert!(withdraw.synthetic);
        assert_eq!(withdraw.prefix_len, 24);

        let (_, down_event) = rx_all.peers.try_recv().unwrap();
        assert_eq!(down_event.state, "down");
        assert_eq!(down_event.peer_asn, 64_512);
        assert_eq!(down_event.reason_code, Some(4));
        assert_eq!(
            down_event.reason.as_deref(),
            Some("remote_system_closed_no_data")
        );
        assert_eq!(down_event.connection_id, "conn-1");

        // Termination emits a router disconnected event.
        let mut term = Bytes::from(vec![3, 0, 0, 0, 6, 5]);
        let outcome = process_bmp_message(state, tx, socket, "conn-1", &mut term)
            .await
            .unwrap();
        assert_eq!(outcome, BmpMessageOutcome::Terminated);
        let (_, disconnected) = rx_all.routers.try_recv().unwrap();
        assert_eq!(disconnected.state, "disconnected");
        assert_eq!(disconnected.event, "disconnected");
        assert_eq!(disconnected.connection_id, "conn-1");
    }

    #[tokio::test]
    async fn reannouncements_publish_path_changes_while_preserving_withdraw_filter_and_single_synthetic_withdraw()
     {
        let socket = "192.0.2.1:11019".parse().unwrap();
        let state = Some(PeerScopedState::<NormalizedMemoryStore>::new());
        let (tx, mut rx_all) = test_sink(32);

        let sent_open = bgp_open_bytes(64_500, None, [192, 0, 2, 1]);
        let recv_open = bgp_open_bytes(64_512, None, [192, 0, 2, 2]);
        let mut peer_up = peer_up_frame(0, 0, [192, 0, 2, 2], 64_512, &sent_open, &recv_open);
        process_bmp_message(state.clone(), tx.clone(), socket, "conn-2", &mut peer_up)
            .await
            .unwrap();
        let _ = rx_all.peers.try_recv().unwrap();

        let prefix = [24, 198, 51, 100];
        let mut first = route_frame(&prefix, &[], &as_path_attr(&[64_512]));
        process_bmp_message(state.clone(), tx.clone(), socket, "conn-2", &mut first)
            .await
            .unwrap();

        let mut reannounced = route_frame(&prefix, &[], &as_path_attr(&[64_513, 64_512]));
        process_bmp_message(
            state.clone(),
            tx.clone(),
            socket,
            "conn-2",
            &mut reannounced,
        )
        .await
        .unwrap();

        let first_update = rx_all.updates.try_recv().unwrap();
        assert!(first_update.announced);
        assert_eq!(first_update.attrs.as_path, vec![64_512]);

        let second_update = rx_all.updates.try_recv().unwrap();
        assert!(second_update.announced);
        assert_eq!(second_update.attrs.as_path, vec![64_513, 64_512]);
        assert!(rx_all.updates.try_recv().is_err());

        // Withdraw of an untracked prefix stays filtered; withdraw of a tracked prefix is emitted once.
        let other_prefix = [24, 203, 0, 113];
        let mut untracked_withdraw = route_frame(&[], &other_prefix, &[]);
        process_bmp_message(
            state.clone(),
            tx.clone(),
            socket,
            "conn-2",
            &mut untracked_withdraw,
        )
        .await
        .unwrap();
        assert!(rx_all.updates.try_recv().is_err());

        let mut tracked_announce = route_frame(&other_prefix, &[], &as_path_attr(&[64_512]));
        process_bmp_message(
            state.clone(),
            tx.clone(),
            socket,
            "conn-2",
            &mut tracked_announce,
        )
        .await
        .unwrap();
        assert!(rx_all.updates.try_recv().unwrap().announced);

        let mut tracked_withdraw = route_frame(&[], &other_prefix, &[]);
        process_bmp_message(
            state.clone(),
            tx.clone(),
            socket,
            "conn-2",
            &mut tracked_withdraw,
        )
        .await
        .unwrap();
        let explicit_withdraw = rx_all.updates.try_recv().unwrap();
        assert!(!explicit_withdraw.announced);
        assert!(!explicit_withdraw.synthetic);

        let mut duplicate_withdraw = route_frame(&[], &other_prefix, &[]);
        process_bmp_message(
            state.clone(),
            tx.clone(),
            socket,
            "conn-2",
            &mut duplicate_withdraw,
        )
        .await
        .unwrap();
        assert!(rx_all.updates.try_recv().is_err());

        // Peer Down emits peer-down first and a single synthetic withdraw for the re-announced prefix.
        while rx_all.order.try_recv().is_ok() {}
        let mut peer_down = peer_down_frame(0, 0, [192, 0, 2, 2], 64_512, 4);
        process_bmp_message(state, tx, socket, "conn-2", &mut peer_down)
            .await
            .unwrap();

        assert_eq!(rx_all.order.try_recv().unwrap(), "peer:down");
        assert_eq!(
            rx_all.order.try_recv().unwrap(),
            "update:synthetic_withdraw"
        );
        assert!(rx_all.order.try_recv().is_err());

        let synthetic = rx_all.updates.try_recv().unwrap();
        assert!(!synthetic.announced);
        assert!(synthetic.synthetic);
        assert_eq!(
            synthetic.prefix_addr,
            "::ffff:198.51.100.0".parse::<std::net::IpAddr>().unwrap()
        );
        assert_eq!(synthetic.prefix_len, 24);
        assert!(rx_all.updates.try_recv().is_err());
    }

    #[tokio::test]
    async fn vrf_peers_sharing_ip_isolate_synthetic_withdraws_by_peer_distinguisher_and_type() {
        let socket = "192.0.2.1:11019".parse().unwrap();
        let state = PeerScopedState::<NormalizedMemoryStore>::new();
        let (tx, mut rx_all) = test_sink(32);

        let shared_peer_ip = [192, 0, 2, 5];
        let rd_a = 0x0000_fc00_0000_0001u64;
        let rd_b = 0x0000_fc00_0000_0002u64;
        let sent_open = bgp_open_bytes(64_500, None, [192, 0, 2, 1]);
        let recv_open = bgp_open_bytes(64_512, None, shared_peer_ip);

        // Bring up three peers sharing the same peer IP: two RD VRFs and one Global instance.
        for (peer_type, rd) in [(1, rd_a), (1, rd_b), (0, 0)] {
            let mut up = peer_up_frame(
                peer_type,
                rd,
                shared_peer_ip,
                64_512,
                &sent_open,
                &recv_open,
            );
            process_bmp_message(Some(state.clone()), tx.clone(), socket, "conn-vrf", &mut up)
                .await
                .unwrap();
            let _ = rx_all.peers.try_recv().unwrap();
        }
        assert_eq!(state.scope_count().await, 3);

        // Announce overlapping and distinct prefixes across the three scopes.
        let shared_prefix = [24, 198, 51, 100];
        let rd_a_only = [24, 203, 0, 113];
        let rd_b_only = [24, 192, 0, 2];
        let global_only = [24, 198, 51, 101];

        for (peer_type, rd, prefix) in [
            (1, rd_a, shared_prefix),
            (1, rd_a, rd_a_only),
            (1, rd_b, shared_prefix),
            (1, rd_b, rd_b_only),
            (0, 0, global_only),
        ] {
            let mut route = route_frame_for_peer(
                peer_type,
                rd,
                shared_peer_ip,
                64_512,
                &prefix,
                &[],
                &as_path_attr(&[64_512]),
            );
            process_bmp_message(
                Some(state.clone()),
                tx.clone(),
                socket,
                "conn-vrf",
                &mut route,
            )
            .await
            .unwrap();
            assert!(rx_all.updates.try_recv().unwrap().announced);
        }

        // Peer Down on RD A must withdraw only RD A's prefixes and prune only RD A's scope.
        let mut down_a = peer_down_frame(1, rd_a, shared_peer_ip, 64_512, 4);
        process_bmp_message(
            Some(state.clone()),
            tx.clone(),
            socket,
            "conn-vrf",
            &mut down_a,
        )
        .await
        .unwrap();
        let (_, down_event_a) = rx_all.peers.try_recv().unwrap();
        assert_eq!(down_event_a.peer_distinguisher, rd_a.to_string());

        let mut withdrawn_a = Vec::new();
        while let Ok(u) = rx_all.updates.try_recv() {
            assert!(!u.announced);
            assert!(u.synthetic);
            withdrawn_a.push(u.prefix_addr.to_string());
        }
        withdrawn_a.sort();
        assert_eq!(
            withdrawn_a,
            vec!["::ffff:198.51.100.0", "::ffff:203.0.113.0"]
        );
        assert_eq!(state.scope_count().await, 2);

        // RD B still tracks its overlapping prefix: explicit withdraw must still emit.
        let mut explicit_b =
            route_frame_for_peer(1, rd_b, shared_peer_ip, 64_512, &[], &shared_prefix, &[]);
        process_bmp_message(
            Some(state.clone()),
            tx.clone(),
            socket,
            "conn-vrf",
            &mut explicit_b,
        )
        .await
        .unwrap();
        let explicit_withdraw = rx_all.updates.try_recv().unwrap();
        assert!(!explicit_withdraw.announced);
        assert!(!explicit_withdraw.synthetic);
        assert_eq!(
            explicit_withdraw.prefix_addr.to_string(),
            "::ffff:198.51.100.0"
        );

        // Peer Down on RD B withdraws only RD B's remaining prefix; Global scope stays intact.
        let mut down_b = peer_down_frame(1, rd_b, shared_peer_ip, 64_512, 4);
        process_bmp_message(
            Some(state.clone()),
            tx.clone(),
            socket,
            "conn-vrf",
            &mut down_b,
        )
        .await
        .unwrap();
        let _ = rx_all.peers.try_recv().unwrap();
        let synth_b = rx_all.updates.try_recv().unwrap();
        assert!(!synth_b.announced);
        assert!(synth_b.synthetic);
        assert_eq!(synth_b.prefix_addr.to_string(), "::ffff:192.0.2.0");
        assert!(rx_all.updates.try_recv().is_err());
        assert_eq!(state.scope_count().await, 1);

        // Peer Down on Global withdraws Global's prefix and empties all scopes.
        let mut down_global = peer_down_frame(0, 0, shared_peer_ip, 64_512, 4);
        process_bmp_message(
            Some(state.clone()),
            tx.clone(),
            socket,
            "conn-vrf",
            &mut down_global,
        )
        .await
        .unwrap();
        let _ = rx_all.peers.try_recv().unwrap();
        let synth_global = rx_all.updates.try_recv().unwrap();
        assert!(!synth_global.announced);
        assert!(synth_global.synthetic);
        assert_eq!(synth_global.prefix_addr.to_string(), "::ffff:198.51.101.0");
        assert!(rx_all.updates.try_recv().is_err());
        assert_eq!(state.scope_count().await, 0);
    }

    #[test]
    fn decodes_gobgp_add_path_route_monitoring_frame() {
        let frame = hex::decode("030000009000000000000000000000000000000000000000000000000a000204000620ea0a00020469c6b51c00000000ffffffffffffffffffffffffffffffff00600200000015400101004002004003040a00020440050400000064200a2ba0c320178a7c1220178a7c161a0a2a9e401b178a7c0020178a7c0218c0a806200a2b87ad100a2b200a2b8e3e200a2b4e00").unwrap();
        let mut bytes = Bytes::from(frame);
        let message = decode_bmp_message(&mut bytes).expect("captured GoBGP frame should decode");

        match message.message_body {
            BmpMessageBody::RouteMonitoring(route_monitoring) => {
                assert!(
                    matches!(
                        route_monitoring.bgp_message,
                        bgpkit_parser::models::BgpMessage::Update(_)
                    ),
                    "route-monitoring body should contain a BGP UPDATE"
                );
            }
            other => panic!("expected route monitoring, got {other:?}"),
        }
    }

    #[test]
    fn decodes_gobgp_peer_up_with_malformed_second_open_length() {
        let frame = hex::decode("03000000b403000000000000000000000000000000000000000000000a000203000620ea0a00020369c6b97b000000000000000000000000000000000a2a446ebe9100b3ffffffffffffffffffffffffffffffff002d01045ba0005accd1333b10020e02000104000100014104000620eaffffffffffffffffffffffffffffffff003f01045ba000f00a000203260224010400010001020040060078000101004104000620ea4508000101034600470046004700").unwrap();
        let mut bytes = Bytes::from(frame);
        let message =
            decode_bmp_message(&mut bytes).expect("captured GoBGP peer-up frame should decode");

        match message.message_body {
            BmpMessageBody::PeerUpNotification(peer_up) => {
                assert_eq!(peer_up.local_port, 48785);
                assert_eq!(peer_up.remote_port, 179);
            }
            other => panic!("expected peer up notification, got {other:?}"),
        }
    }

    #[test]
    fn clamps_invalid_declared_open_length_for_placeholder_recovery() {
        assert_eq!(
            fallback_bgp_open_consume_len(&Bytes::from_static(&[0; 40]), false).unwrap(),
            29
        );

        let mut oversized = [0u8; 64];
        oversized[16] = 0x20;
        oversized[17] = 0x00;
        assert_eq!(
            fallback_bgp_open_consume_len(&Bytes::copy_from_slice(&oversized), false).unwrap(),
            64
        );
    }
}

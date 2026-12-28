use crate::model::{
    peer_down_payload, peer_up_payload, router_connected_payload, router_disconnected_payload,
};
use crate::publisher::BmpEventSender;
use anyhow::{Context, Result};
use arancini_lib::processor::{peer_down_notification, peer_up_notification};
use arancini_lib::sender::UpdateSender;
use arancini_lib::session::RouteSession;
use arancini_lib::state::{AsyncState, new_state};
use arancini_lib::state_store::memory::MemoryStore;
use arancini_lib::state_store::store::StateStore;
use arancini_lib::update::{Update, UpdateMetadata, decode_updates, new_metadata};
use bgpkit_parser::bmp::messages::{BmpMessageBody, RouteMonitoring};
use bgpkit_parser::models::{AttributeValue, BgpMessage};
use bytes::Bytes;
use chrono::Utc;
use log::debug;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;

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

/// Each router connection owns one decoder and one routing table. Arancini
/// indexes the table by peer identity, family, policy, direction and path ID.
pub struct Session {
    decoder: RouteSession,
    routes: AsyncState<MemoryStore>,
}

#[derive(Clone)]
struct Routes<S>(S);

impl<S: BmpEventSender + Clone> UpdateSender for Routes<S> {
    fn send<'a>(&'a self, update: Update) -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        self.0.send_route_update(update)
    }
}

impl Session {
    pub fn new() -> Self {
        Self {
            decoder: RouteSession::default(),
            routes: new_state(MemoryStore::new()),
        }
    }

    #[cfg(test)]
    async fn peer_count(&self) -> usize {
        self.routes.lock().await.store.get_peers().len()
    }

    pub async fn process<S: BmpEventSender + Clone>(
        &mut self,
        tx: S,
        socket: SocketAddr,
        connection_id: &str,
        bytes: &mut Bytes,
    ) -> Result<BmpMessageOutcome> {
        let frame_len = bytes.len();
        debug!("{socket}: received BMP frame: len={frame_len}");
        let message = decode_bmp_message(&mut self.decoder, bytes).with_context(|| {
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
                let metadata = metadata.ok_or_else(|| {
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
                let peer = metadata.peer_addr;
                peer_up_notification(Some(self.routes.clone()), Routes(tx), metadata, body)
                    .await
                    .with_context(|| {
                        format!("{socket}: PeerUpNotification processing failed for peer {peer}")
                    })?;
            }
            BmpMessageBody::RouteMonitoring(body) => {
                let metadata = metadata.ok_or_else(|| {
                    anyhow::anyhow!("{socket}: RouteMonitoring: no per-peer header")
                })?;
                validate_prefix_count(&body.bgp_message)?;
                if !metadata.peer_addr.is_unspecified() {
                    let peer_addr = metadata.peer_addr;
                    let peer_asn = metadata.peer_asn;
                    self.process_route_monitoring(&tx, metadata, body)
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
                let metadata = metadata.ok_or_else(|| {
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
                let event =
                    peer_down_payload(socket.ip(), &header, reason, connection_id, Utc::now());
                tx.send_peer_event(socket.ip(), event)
                    .await
                    .with_context(|| {
                        format!(
                            "{socket}: failed publishing BMP Peer Down event for peer {}",
                            metadata.peer_addr
                        )
                    })?;
                let peer = metadata.peer_addr;
                peer_down_notification(Some(self.routes.clone()), Routes(tx), metadata, body)
                    .await
                    .with_context(|| {
                        format!("{socket}: PeerDownNotification processing failed for peer {peer}")
                    })?;
            }
            BmpMessageBody::TerminationMessage(_) => {
                debug!("{socket}: TerminationMessage");
                let event = router_disconnected_payload(socket.ip(), connection_id, Utc::now());
                tx.send_router_event(socket.ip(), event)
                    .await
                    .with_context(|| {
                        format!("{socket}: failed publishing BMP disconnected event")
                    })?;
                return Ok(BmpMessageOutcome::Terminated);
            }
            BmpMessageBody::StatsReport(_) => {
                debug!("{socket}: StatsReport");
            }
        }

        Ok(BmpMessageOutcome::Continue)
    }

    async fn process_route_monitoring<S: BmpEventSender>(
        &self,
        tx: &S,
        metadata: UpdateMetadata,
        body: RouteMonitoring,
    ) -> Result<()> {
        let Some(mut updates) = decode_updates(body, metadata) else {
            return Ok(());
        };
        if updates.is_empty() {
            return Ok(());
        }
        // A repeated announcement can carry a changed AS path or next hop.
        // Filter only unknown withdrawals, reusing the decoded vector. Never
        // hold the route table while waiting for a broker acknowledgement.
        {
            let mut routes = self.routes.lock().await;
            updates.retain(|update| {
                let changed = routes
                    .store
                    .update(&update.router_addr, &update.peer_key(), update);
                update.announced || changed
            });
        }
        for update in updates {
            tx.send_route_update(update).await?;
        }
        Ok(())
    }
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

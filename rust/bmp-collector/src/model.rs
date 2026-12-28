use arancini_lib::update::Update;
use bgpkit_parser::bmp::messages::{BmpPeerType, BmpPerPeerHeader, PeerDownReason};
use bgpkit_parser::models::{BgpMessage, CapabilityValue, ParamValue};
use chrono::{DateTime, Utc};
pub use serviceradar_telemetry_proto::{
    BmpPeerEvent as PeerEventPayload, BmpRouterEvent as RouterEventPayload,
};
use std::net::IpAddr;

#[derive(Debug, Clone)]
pub struct RouteUpdate {
    pub update: Update,
    pub path_id: Option<u32>,
}

pub fn peer_up_payload(
    router_addr: IpAddr,
    header: &BmpPerPeerHeader,
    sent_open: &BgpMessage,
    connection_id: &str,
    now: DateTime<Utc>,
) -> PeerEventPayload {
    PeerEventPayload {
        router_addr: canonical_ip_string(router_addr),
        peer_type: peer_type_label(header.peer_type).to_string(),
        peer_distinguisher: header.peer_distinguisher.to_string(),
        peer_addr: canonical_ip_string(header.peer_ip),
        peer_bgp_id: header.peer_bgp_id.to_string(),
        peer_asn: header.peer_asn.to_u32(),
        local_asn: extract_local_asn(sent_open),
        state: "up".to_string(),
        reason_code: None,
        reason: None,
        timestamp_ns: peer_header_timestamp(header, now)
            .timestamp_nanos_opt()
            .unwrap_or_default(),
        connection_id: connection_id.to_string(),
    }
}

pub fn peer_down_payload(
    router_addr: IpAddr,
    header: &BmpPerPeerHeader,
    reason: PeerDownReason,
    connection_id: &str,
    now: DateTime<Utc>,
) -> PeerEventPayload {
    PeerEventPayload {
        router_addr: canonical_ip_string(router_addr),
        peer_type: peer_type_label(header.peer_type).to_string(),
        peer_distinguisher: header.peer_distinguisher.to_string(),
        peer_addr: canonical_ip_string(header.peer_ip),
        peer_bgp_id: header.peer_bgp_id.to_string(),
        peer_asn: header.peer_asn.to_u32(),
        local_asn: None,
        state: "down".to_string(),
        reason_code: Some(u32::from(u8::from(reason))),
        reason: Some(peer_down_reason_label(reason).to_string()),
        timestamp_ns: peer_header_timestamp(header, now)
            .timestamp_nanos_opt()
            .unwrap_or_default(),
        connection_id: connection_id.to_string(),
    }
}

pub fn router_connected_payload(
    router_addr: IpAddr,
    connection_id: &str,
    now: DateTime<Utc>,
) -> RouterEventPayload {
    RouterEventPayload {
        router_addr: canonical_ip_string(router_addr),
        state: "connected".to_string(),
        event: "connected".to_string(),
        connection_id: connection_id.to_string(),
        timestamp_ns: now.timestamp_nanos_opt().unwrap_or_default(),
    }
}

pub fn router_heartbeat_payload(
    router_addr: IpAddr,
    connection_id: &str,
    now: DateTime<Utc>,
) -> RouterEventPayload {
    RouterEventPayload {
        router_addr: canonical_ip_string(router_addr),
        state: "connected".to_string(),
        event: "heartbeat".to_string(),
        connection_id: connection_id.to_string(),
        timestamp_ns: now.timestamp_nanos_opt().unwrap_or_default(),
    }
}

pub fn router_disconnected_payload(
    router_addr: IpAddr,
    connection_id: &str,
    now: DateTime<Utc>,
) -> RouterEventPayload {
    RouterEventPayload {
        router_addr: canonical_ip_string(router_addr),
        state: "disconnected".to_string(),
        event: "disconnected".to_string(),
        connection_id: connection_id.to_string(),
        timestamp_ns: now.timestamp_nanos_opt().unwrap_or_default(),
    }
}

fn peer_type_label(peer_type: BmpPeerType) -> &'static str {
    match peer_type {
        BmpPeerType::Global => "global",
        BmpPeerType::RD => "rd",
        BmpPeerType::Local => "local",
        BmpPeerType::LocalRib => "local_rib",
    }
}

fn peer_down_reason_label(reason: PeerDownReason) -> &'static str {
    match reason {
        PeerDownReason::Reserved => "reserved",
        PeerDownReason::LocalSystemClosedNotificationPduFollows => {
            "local_system_closed_notification"
        }
        PeerDownReason::LocalSystemClosedFsmEvenFollows => "local_system_closed_fsm_event",
        PeerDownReason::RemoteSystemClosedNotificationPduFollows => {
            "remote_system_closed_notification"
        }
        PeerDownReason::RemoteSystemsClosedNoData => "remote_system_closed_no_data",
        PeerDownReason::PeerDeConfigured => "peer_deconfigured",
        PeerDownReason::LocalSystemClosedTlvDataFollows => "local_system_closed_tlv",
    }
}

fn extract_local_asn(sent_open: &BgpMessage) -> Option<u32> {
    const AS_TRANS: u32 = 23_456;
    let BgpMessage::Open(open) = sent_open else {
        return None;
    };
    for opt in &open.opt_params {
        if let ParamValue::Capacities(caps) = &opt.param_value {
            for cap in caps {
                if let CapabilityValue::FourOctetAs(four) = &cap.value
                    && four.asn != 0
                {
                    return Some(four.asn);
                }
            }
        }
    }
    let header_asn = open.asn.to_u32();
    if header_asn != 0 && header_asn != AS_TRANS {
        Some(header_asn)
    } else {
        None
    }
}

fn peer_header_timestamp(header: &BmpPerPeerHeader, fallback: DateTime<Utc>) -> DateTime<Utc> {
    if header.timestamp.is_finite() && header.timestamp > 0.0 {
        let secs = header.timestamp.trunc() as i64;
        let nanos = ((header.timestamp.fract()) * 1_000_000_000.0).round() as u32;
        if let Some(dt) = DateTime::from_timestamp(secs, nanos.min(999_999_999)) {
            return dt;
        }
    }
    fallback
}

// Arancini uses IPv4-mapped IPv6 addresses internally so its fixed-width wire
// representations and state keys work uniformly. Peer and router protobuf events use
// canonical text so mapped addresses match IPv4 session keys in Core.
pub fn canonical_ip_string(ip: IpAddr) -> String {
    ip.to_canonical().to_string()
}

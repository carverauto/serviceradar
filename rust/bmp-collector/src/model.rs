use arancini_lib::update::Update;
use bgpkit_parser::bmp::messages::{BmpPeerType, BmpPerPeerHeader, PeerDownReason};
use bgpkit_parser::models::{BgpMessage, CapabilityValue, ParamValue};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::net::IpAddr;

#[derive(Debug, Serialize)]
pub struct UpdatePayload<'a> {
    pub time_received_ns: String,
    pub time_bmp_header_ns: String,
    pub router_addr: String,
    pub router_port: u16,
    pub peer_addr: String,
    pub peer_bgp_id: String,
    pub peer_asn: u32,
    pub prefix_addr: String,
    pub prefix_len: u8,
    pub is_post_policy: bool,
    pub is_adj_rib_out: bool,
    pub announced: bool,
    pub synthetic: bool,
    pub attrs: UpdateAttrs<'a>,
}

#[derive(Debug, Serialize)]
pub struct UpdateAttrs<'a> {
    pub origin: &'a str,
    pub as_path: &'a [u32],
    pub next_hop: Option<String>,
    pub multi_exit_discriminator: Option<u32>,
    pub local_preference: Option<u32>,
    pub only_to_customer: Option<u32>,
    pub atomic_aggregate: bool,
    pub aggregator_asn: Option<u32>,
    pub aggregator_bgp_id: Option<u32>,
    pub communities: &'a [(u32, u16)],
    pub extended_communities: &'a [(u8, u8, Vec<u8>)],
    pub large_communities: &'a [(u32, u32, u32)],
    pub originator_id: Option<u32>,
    pub cluster_list: &'a [u32],
    pub mp_reach_afi: Option<u16>,
    pub mp_reach_safi: Option<u8>,
    pub mp_unreach_afi: Option<u16>,
    pub mp_unreach_safi: Option<u8>,
}

pub fn to_payload(update: &Update) -> UpdatePayload<'_> {
    UpdatePayload {
        time_received_ns: update.time_received_ns.to_rfc3339(),
        time_bmp_header_ns: update.time_bmp_header_ns.to_rfc3339(),
        router_addr: canonical_ip_string(update.router_addr),
        router_port: update.router_port,
        peer_addr: canonical_ip_string(update.peer_addr),
        peer_bgp_id: update.peer_bgp_id.to_string(),
        peer_asn: update.peer_asn,
        prefix_addr: canonical_ip_string(update.prefix_addr),
        prefix_len: update.prefix_len,
        is_post_policy: update.is_post_policy,
        is_adj_rib_out: update.is_adj_rib_out,
        announced: update.announced,
        synthetic: update.synthetic,
        attrs: UpdateAttrs {
            origin: update.attrs.origin.as_str(),
            as_path: update.attrs.as_path.as_slice(),
            next_hop: update.attrs.next_hop.map(canonical_ip_string),
            multi_exit_discriminator: update.attrs.multi_exit_discriminator,
            local_preference: update.attrs.local_preference,
            only_to_customer: update.attrs.only_to_customer,
            atomic_aggregate: update.attrs.atomic_aggregate,
            aggregator_asn: update.attrs.aggregator_asn,
            aggregator_bgp_id: update.attrs.aggregator_bgp_id,
            communities: update.attrs.communities.as_slice(),
            extended_communities: update.attrs.extended_communities.as_slice(),
            large_communities: update.attrs.large_communities.as_slice(),
            originator_id: update.attrs.originator_id,
            cluster_list: update.attrs.cluster_list.as_slice(),
            mp_reach_afi: update.attrs.mp_reach_afi,
            mp_reach_safi: update.attrs.mp_reach_safi,
            mp_unreach_afi: update.attrs.mp_unreach_afi,
            mp_unreach_safi: update.attrs.mp_unreach_safi,
        },
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PeerEventPayload {
    pub router_addr: String,
    pub peer_type: String,
    pub peer_distinguisher: String,
    pub peer_addr: String,
    pub peer_bgp_id: String,
    pub peer_asn: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_asn: Option<u32>,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason_code: Option<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub timestamp: String,
    pub connection_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouterEventPayload {
    pub router_addr: String,
    pub state: String,
    pub event: String,
    pub connection_id: String,
    pub timestamp: String,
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
        timestamp: peer_header_timestamp(header, now).to_rfc3339(),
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
        reason_code: Some(u8::from(reason)),
        reason: Some(peer_down_reason_label(reason).to_string()),
        timestamp: peer_header_timestamp(header, now).to_rfc3339(),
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
        timestamp: now.to_rfc3339(),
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
        timestamp: now.to_rfc3339(),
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
        timestamp: now.to_rfc3339(),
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
// representations and state keys work uniformly. The ServiceRadar JSON event
// contract is human-facing, however: render only the mapped form as IPv4 while
// preserving genuine IPv6 addresses.
pub fn canonical_ip_string(ip: IpAddr) -> String {
    match ip {
        IpAddr::V4(v4) => v4.to_string(),
        IpAddr::V6(v6) => v6
            .to_ipv4_mapped()
            .map(IpAddr::V4)
            .unwrap_or(IpAddr::V6(v6))
            .to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use arancini_lib::update::UpdateAttributes;
    use chrono::Utc;
    use std::net::{Ipv4Addr, Ipv6Addr};
    use std::sync::Arc;

    fn update(
        router_addr: IpAddr,
        peer_addr: IpAddr,
        prefix_addr: IpAddr,
        next_hop: Option<IpAddr>,
    ) -> Update {
        Update {
            time_received_ns: Utc::now(),
            time_bmp_header_ns: Utc::now(),
            router_addr,
            router_port: 11_019,
            peer_addr,
            peer_bgp_id: Ipv4Addr::new(192, 0, 2, 1),
            peer_asn: 64_512,
            prefix_addr,
            prefix_len: 24,
            is_post_policy: false,
            is_adj_rib_out: false,
            announced: true,
            synthetic: false,
            attrs: Arc::new(UpdateAttributes {
                next_hop,
                ..Default::default()
            }),
        }
    }

    #[test]
    fn payload_converts_ipv4_mapped_addresses_to_ipv4() {
        let mapped = |octets: [u8; 4]| IpAddr::V6(Ipv4Addr::from(octets).to_ipv6_mapped());

        let event = update(
            mapped([10, 42, 57, 39]),
            mapped([169, 254, 0, 179]),
            mapped([10, 43, 73, 194]),
            Some(mapped([10, 42, 57, 1])),
        );
        let payload = serde_json::to_value(to_payload(&event)).expect("serialize BMP payload");

        assert_eq!(payload["router_addr"], "10.42.57.39");
        assert_eq!(payload["peer_addr"], "169.254.0.179");
        assert_eq!(payload["prefix_addr"], "10.43.73.194");
        assert_eq!(payload["attrs"]["next_hop"], "10.42.57.1");
    }

    #[test]
    fn payload_preserves_genuine_ipv6_addresses() {
        let router: Ipv6Addr = "2001:db8:1::39".parse().unwrap();
        let peer: Ipv6Addr = "2001:db8:2::179".parse().unwrap();
        let prefix: Ipv6Addr = "2001:db8:3::".parse().unwrap();
        let next_hop: Ipv6Addr = "2001:db8:4::1".parse().unwrap();
        let expected_next_hop = next_hop.to_string();

        let event = update(
            IpAddr::V6(router),
            IpAddr::V6(peer),
            IpAddr::V6(prefix),
            Some(IpAddr::V6(next_hop)),
        );
        let payload = serde_json::to_value(to_payload(&event)).expect("serialize BMP payload");

        assert_eq!(payload["router_addr"], router.to_string());
        assert_eq!(payload["peer_addr"], peer.to_string());
        assert_eq!(payload["prefix_addr"], prefix.to_string());
        assert_eq!(payload["attrs"]["next_hop"], expected_next_hop);
    }
}

use anyhow::{Context, Result};
use bgpkit_parser::bgp::messages::parse_bgp_message;
use bgpkit_parser::bmp::messages::{
    BmpMessage, BmpMessageBody, BmpMsgType, PeerUpNotification, PeerUpNotificationTlv,
    PeerUpTlvType, RouteMonitoring, parse_bmp_common_header, parse_initiation_message,
    parse_peer_down_notification, parse_per_peer_header, parse_route_mirroring, parse_stats_report,
    parse_termination_message,
};
use bgpkit_parser::error::BgpValidationWarning;
use bgpkit_parser::models::{Afi, Asn, AsnLength, AttrType, BgpMessage, BgpOpenMessage};
use bytes::Bytes;
use log::debug;
use std::net::Ipv4Addr;

pub(super) fn decode_bmp_message(bytes: &mut Bytes) -> Result<BmpMessage> {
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
    let attempt = |add_path| -> Result<_> {
        let mut cursor = data.clone();
        let message = parse_bgp_message(&mut cursor, add_path, asn_len)?;
        if has_malformed_nlri(&message) {
            anyhow::bail!("malformed route-monitoring NLRI");
        }
        Ok((cursor, message))
    };

    let (remaining, bgp_message) = attempt(false).or_else(|primary| {
        attempt(true).with_context(|| {
            format!("route-monitoring Add-Path retry failed after initial parse error: {primary}")
        })
    })?;
    *data = remaining;
    Ok(RouteMonitoring {
        bgp_message,
        tlvs: Vec::new(),
    })
}

fn has_malformed_nlri(message: &BgpMessage) -> bool {
    let BgpMessage::Update(update) = message else {
        return false;
    };
    update
        .attributes
        .validation_warnings()
        .iter()
        .any(|warning| {
            matches!(
                warning,
                BgpValidationWarning::MalformedNlri { .. }
                    | BgpValidationWarning::OptionalAttributeError {
                        attr_type: AttrType::MP_REACHABLE_NLRI | AttrType::MP_UNREACHABLE_NLRI,
                        ..
                    }
                    | BgpValidationWarning::PartialAttributeError {
                        attr_type: AttrType::MP_REACHABLE_NLRI | AttrType::MP_UNREACHABLE_NLRI,
                        ..
                    }
            )
        })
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

pub(super) fn fallback_bgp_open_consume_len(
    data: &Bytes,
    consume_all_on_failure: bool,
) -> Result<usize> {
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

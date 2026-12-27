use std::fmt;

use crate::dpi::text_headers::{MAX_TOKEN_LEN, bounded_slice, sanitize_bytes};

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DhcpObservation {
    pub message_type: Option<DhcpMessageType>,
    pub option_order: Vec<u16>,
    pub parameter_request_list: Vec<u16>,
    pub vendor_class_present: bool,
}

impl DhcpObservation {
    #[allow(dead_code)]
    pub fn satori_message_type(&self) -> Option<&'static str> {
        self.message_type.map(DhcpMessageType::satori_name)
    }

    #[allow(dead_code)]
    pub fn option_order_csv(&self) -> String {
        csv_u16(&self.option_order)
    }

    #[allow(dead_code)]
    pub fn parameter_request_list_csv(&self) -> String {
        csv_u16(&self.parameter_request_list)
    }
}

/// Internal-only DHCP view retaining bounded Options 60/16, 12/39, 61/1, and
/// `chaddr` strictly for local rule-pack classification. Raw sensitive strings
/// are redacted in `Debug` and must never leave netprobe unless explicitly
/// authorized by `VisibilityProfile.dpi.capture.*`.
#[derive(Clone, Eq, PartialEq)]
pub struct DhcpInternalObservation {
    pub summary: DhcpObservation,
    pub chaddr: Option<[u8; 6]>,
    pub client_id_type: Option<u8>,
    pub duid_type: Option<u16>,
    pub enterprise_number: Option<u32>,
    vendor_class: Option<String>,
    hostname: Option<String>,
}

impl DhcpInternalObservation {
    pub fn vendor_class(&self) -> Option<&str> {
        self.vendor_class.as_deref()
    }

    pub fn hostname(&self) -> Option<&str> {
        self.hostname.as_deref()
    }
}

impl fmt::Debug for DhcpInternalObservation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DhcpInternalObservation")
            .field("summary", &self.summary)
            .field("chaddr", &self.chaddr)
            .field("client_id_type", &self.client_id_type)
            .field("duid_type", &self.duid_type)
            .field("enterprise_number", &self.enterprise_number)
            .field(
                "vendor_class",
                &self.vendor_class.as_ref().map(|_| "<redacted>"),
            )
            .field("hostname", &self.hostname.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DhcpMessageType {
    Discover,
    Offer,
    Request,
    Decline,
    Ack,
    Nak,
    Release,
    Inform,
    Other(u8),
}

impl DhcpMessageType {
    #[allow(dead_code)]
    pub fn satori_name(self) -> &'static str {
        match self {
            Self::Discover => "Discover",
            Self::Offer => "Offer",
            Self::Request => "Request",
            Self::Decline => "Decline",
            Self::Ack => "Ack",
            Self::Nak => "Nak",
            Self::Release => "Release",
            Self::Inform => "Inform",
            Self::Other(_) => "Other",
        }
    }
}

const DHCPV4_MIN_LEN: usize = 240;
const DHCPV4_MAGIC_COOKIE_OFFSET: usize = 236;
const DHCPV4_OPTIONS_OFFSET: usize = 240;
const DHCPV4_MAGIC_COOKIE: [u8; 4] = [99, 130, 83, 99];
const DHCP_OPTION_HOSTNAME: u8 = 12;
const DHCP_MESSAGE_TYPE_OPTION: u8 = 53;
const DHCP_PARAMETER_REQUEST_LIST_OPTION: u8 = 55;
const DHCP_VENDOR_CLASS_OPTION: u8 = 60;
const DHCP_CLIENT_ID_OPTION: u8 = 61;
const DHCP_END_OPTION: u8 = 255;
const DHCP_PAD_OPTION: u8 = 0;
const DHCPV6_OPTION_CLIENT_ID: u16 = 1;
const DHCPV6_OPTION_ORO: u16 = 6;
const DHCPV6_OPTION_VENDOR_CLASS: u16 = 16;
const DHCPV6_OPTION_FQDN: u16 = 39;
const MAX_OPTIONS: usize = 64;
const MAX_PRL_LEN: usize = 64;

pub fn parse_dhcpv4(payload: &[u8]) -> Option<DhcpObservation> {
    parse_dhcpv4_internal(payload).map(|internal| internal.summary)
}

pub fn parse_dhcpv4_internal(payload: &[u8]) -> Option<DhcpInternalObservation> {
    let payload = bounded_slice(payload);
    if payload.len() < DHCPV4_MIN_LEN {
        return None;
    }
    if payload[DHCPV4_MAGIC_COOKIE_OFFSET..DHCPV4_OPTIONS_OFFSET] != DHCPV4_MAGIC_COOKIE {
        return None;
    }

    let hlen = payload[2];
    let chaddr = if payload[1] == 1 && hlen == 6 {
        let octets: [u8; 6] = payload.get(28..34)?.try_into().ok()?;
        (octets != [0; 6]).then_some(octets)
    } else {
        None
    };

    let mut summary = DhcpObservation {
        message_type: None,
        option_order: Vec::new(),
        parameter_request_list: Vec::new(),
        vendor_class_present: false,
    };
    let mut vendor_class = None;
    let mut hostname = None;
    let mut client_id_type = None;
    let mut offset = DHCPV4_OPTIONS_OFFSET;
    let mut seen_options = 0usize;

    while offset < payload.len() && seen_options < MAX_OPTIONS {
        let code = payload[offset];
        offset += 1;

        match code {
            DHCP_PAD_OPTION => continue,
            DHCP_END_OPTION => break,
            _ => {}
        }

        let length = usize::from(*payload.get(offset)?);
        offset += 1;
        let value = payload.get(offset..offset.checked_add(length)?)?;
        offset += length;
        seen_options += 1;
        summary.option_order.push(u16::from(code));

        match code {
            DHCP_MESSAGE_TYPE_OPTION if value.len() == 1 => {
                summary.message_type = Some(message_type(value[0]));
            }
            DHCP_PARAMETER_REQUEST_LIST_OPTION => {
                summary
                    .parameter_request_list
                    .extend(value.iter().take(MAX_PRL_LEN).copied().map(u16::from));
            }
            DHCP_VENDOR_CLASS_OPTION => {
                summary.vendor_class_present = true;
                vendor_class = sanitize_bytes(value, MAX_TOKEN_LEN);
            }
            DHCP_OPTION_HOSTNAME => {
                hostname = sanitize_bytes(value, MAX_TOKEN_LEN);
            }
            DHCP_CLIENT_ID_OPTION => {
                client_id_type = value.first().copied();
            }
            _ => {}
        }
    }

    if summary.message_type.is_none()
        && summary.option_order.is_empty()
        && summary.parameter_request_list.is_empty()
    {
        return None;
    }

    Some(DhcpInternalObservation {
        summary,
        chaddr,
        client_id_type,
        duid_type: None,
        enterprise_number: None,
        vendor_class,
        hostname,
    })
}

pub fn parse_dhcpv6(payload: &[u8]) -> Option<DhcpObservation> {
    parse_dhcpv6_internal(payload).map(|internal| internal.summary)
}

pub fn parse_dhcpv6_internal(payload: &[u8]) -> Option<DhcpInternalObservation> {
    let payload = bounded_slice(payload);
    if payload.len() < 4 {
        return None;
    }
    let msg_code = payload[0];
    if msg_code == 0 || msg_code > 13 {
        return None;
    }

    let mut summary = DhcpObservation {
        message_type: Some(message_type(msg_code)),
        option_order: Vec::new(),
        parameter_request_list: Vec::new(),
        vendor_class_present: false,
    };
    let mut vendor_class = None;
    let mut hostname = None;
    let mut duid_type = None;
    let mut enterprise_number = None;
    let mut offset = 4usize;
    let mut seen_options = 0usize;

    while offset + 4 <= payload.len() && seen_options < MAX_OPTIONS {
        let code = u16::from_be_bytes([payload[offset], payload[offset + 1]]);
        let length = usize::from(u16::from_be_bytes([
            payload[offset + 2],
            payload[offset + 3],
        ]));
        offset += 4;
        let value = payload.get(offset..offset.checked_add(length)?)?;
        offset += length;
        seen_options += 1;
        summary.option_order.push(code);

        match code {
            DHCPV6_OPTION_CLIENT_ID if value.len() >= 2 => {
                let kind = u16::from_be_bytes([value[0], value[1]]);
                duid_type = Some(kind);
                if kind == 2 && value.len() >= 6 {
                    enterprise_number =
                        Some(u32::from_be_bytes([value[2], value[3], value[4], value[5]]));
                }
            }
            DHCPV6_OPTION_ORO => {
                for chunk in value.as_chunks::<2>().0.iter().take(MAX_PRL_LEN) {
                    summary
                        .parameter_request_list
                        .push(u16::from_be_bytes(*chunk));
                }
            }
            DHCPV6_OPTION_VENDOR_CLASS => {
                summary.vendor_class_present = true;
                if value.len() >= 6 {
                    enterprise_number =
                        Some(u32::from_be_bytes([value[0], value[1], value[2], value[3]]));
                    let class_len = usize::from(u16::from_be_bytes([value[4], value[5]]));
                    if let Some(end) = 6usize.checked_add(class_len)
                        && let Some(class_bytes) = value.get(6..end)
                    {
                        vendor_class = sanitize_bytes(class_bytes, MAX_TOKEN_LEN);
                    }
                } else {
                    vendor_class = sanitize_bytes(value, MAX_TOKEN_LEN);
                }
            }
            DHCPV6_OPTION_FQDN if value.len() > 1 => {
                hostname = decode_fqdn_labels(&value[1..]);
            }
            _ => {}
        }
    }

    Some(DhcpInternalObservation {
        summary,
        chaddr: None,
        client_id_type: None,
        duid_type,
        enterprise_number,
        vendor_class,
        hostname,
    })
}

fn decode_fqdn_labels(data: &[u8]) -> Option<String> {
    let mut offset = 0usize;
    let mut labels = Vec::new();
    let mut total = 0usize;
    while offset < data.len() && labels.len() < 16 {
        let len = usize::from(data[offset]);
        offset += 1;
        if len == 0 {
            break;
        }
        if len > 63 {
            return None;
        }
        let end = offset.checked_add(len)?;
        let raw = data.get(offset..end)?;
        total = total.checked_add(len + 1)?;
        if total > MAX_TOKEN_LEN {
            break;
        }
        if let Some(label) = sanitize_bytes(raw, len) {
            labels.push(label);
        }
        offset = end;
    }
    (!labels.is_empty()).then(|| labels.join("."))
}

fn message_type(value: u8) -> DhcpMessageType {
    match value {
        1 => DhcpMessageType::Discover,
        2 => DhcpMessageType::Offer,
        3 => DhcpMessageType::Request,
        4 => DhcpMessageType::Decline,
        5 => DhcpMessageType::Ack,
        6 => DhcpMessageType::Nak,
        7 => DhcpMessageType::Release,
        8 => DhcpMessageType::Inform,
        other => DhcpMessageType::Other(other),
    }
}

#[allow(dead_code)]
fn csv_u16(values: &[u16]) -> String {
    values
        .iter()
        .map(u16::to_string)
        .collect::<Vec<_>>()
        .join(",")
}

#[cfg(test)]
mod tests {
    use super::{
        DhcpMessageType, parse_dhcpv4, parse_dhcpv4_internal, parse_dhcpv6, parse_dhcpv6_internal,
    };

    #[test]
    fn parses_dhcpv4_option_presence_without_option_values() {
        let observation = parse_dhcpv4(&dhcpv4_packet()).expect("valid DHCPv4 packet parses");

        assert_eq!(observation.message_type, Some(DhcpMessageType::Discover));
        assert_eq!(observation.option_order_csv(), "53,55,60,12,61");
        assert_eq!(observation.parameter_request_list_csv(), "1,3,6,15");
        assert!(observation.vendor_class_present);

        let debug = format!("{observation:?}");
        assert!(!debug.contains("secret-vendor-class"));
        assert!(!debug.contains("host-secret"));
    }

    #[test]
    fn dhcpv4_internal_retains_fields_locally_with_redacted_debug() {
        let packet = dhcpv4_packet();
        let obs = parse_dhcpv4_internal(&packet).expect("valid DHCPv4 packet parses");
        assert_eq!(obs.chaddr, Some([0x00, 0x00, 0x5e, 0x00, 0x53, 0x10]));
        assert_eq!(obs.vendor_class(), Some("secret-vendor-class"));
        assert_eq!(obs.hostname(), Some("host-secret"));
        assert_eq!(obs.client_id_type, Some(1));

        let debug = format!("{obs:?}");
        assert!(!debug.contains("secret-vendor-class"));
        assert!(!debug.contains("host-secret"));

        for prefix_len in 0..packet.len() {
            let _ = parse_dhcpv4_internal(&packet[..prefix_len]);
        }
    }

    #[test]
    fn parses_dhcpv6_option_presence_without_option_values() {
        let observation = parse_dhcpv6(&dhcpv6_packet()).expect("valid DHCPv6 packet parses");

        assert_eq!(observation.message_type, Some(DhcpMessageType::Discover));
        assert_eq!(observation.option_order_csv(), "1,6,16,39");
        assert_eq!(observation.parameter_request_list_csv(), "23,24");
        assert!(observation.vendor_class_present);

        let debug = format!("{observation:?}");
        assert!(!debug.contains("secret-vendor"));
        assert!(!debug.contains("client.example.com"));
    }

    #[test]
    fn dhcpv6_internal_parses_enterprise_duid_vendor_class_and_redacts_debug() {
        let packet = dhcpv6_packet();
        let obs = parse_dhcpv6_internal(&packet).expect("valid DHCPv6 packet parses");
        assert_eq!(obs.duid_type, Some(2));
        assert_eq!(obs.enterprise_number, Some(32473));
        assert_eq!(obs.vendor_class(), Some("secret-vendor"));
        assert_eq!(obs.hostname(), Some("client.example.com"));

        let debug = format!("{obs:?}");
        assert!(!debug.contains("secret-vendor"));
        assert!(!debug.contains("client.example.com"));

        for prefix_len in 0..packet.len() {
            let _ = parse_dhcpv6_internal(&packet[..prefix_len]);
        }
    }

    #[test]
    fn rejects_truncated_or_cookie_less_dhcpv4_and_invalid_dhcpv6_msg_type() {
        assert!(parse_dhcpv4(&[0; 12]).is_none());

        let mut packet = dhcpv4_packet();
        packet[236..240].copy_from_slice(&[0, 0, 0, 0]);
        assert!(parse_dhcpv4(&packet).is_none());

        let mut bad_v6 = dhcpv6_packet();
        bad_v6[0] = 99;
        assert!(parse_dhcpv6_internal(&bad_v6).is_none());
    }

    fn dhcpv4_packet() -> Vec<u8> {
        let mut packet = vec![0u8; 240];
        packet[0] = 1;
        packet[1] = 1;
        packet[2] = 6;
        packet[28..34].copy_from_slice(&[0x00, 0x00, 0x5e, 0x00, 0x53, 0x10]);
        packet[236..240].copy_from_slice(&[99, 130, 83, 99]);
        packet.extend_from_slice(&[53, 1, 1]);
        packet.extend_from_slice(&[55, 4, 1, 3, 6, 15]);
        packet.extend_from_slice(&[60, 19]);
        packet.extend_from_slice(b"secret-vendor-class");
        packet.extend_from_slice(&[12, 11]);
        packet.extend_from_slice(b"host-secret");
        packet.extend_from_slice(&[61, 7, 1, 0x00, 0x00, 0x5e, 0x00, 0x53, 0x10]);
        packet.push(255);
        packet
    }

    fn dhcpv6_packet() -> Vec<u8> {
        let mut packet = vec![1, 0xaa, 0xbb, 0xcc];
        // Option 1: DUID-EN (type 2, documentation PEN 32473)
        packet.extend_from_slice(&1u16.to_be_bytes());
        packet.extend_from_slice(&8u16.to_be_bytes());
        packet.extend_from_slice(&2u16.to_be_bytes());
        packet.extend_from_slice(&32473u32.to_be_bytes());
        packet.extend_from_slice(&[0x01, 0x02]);
        // Option 6: ORO
        packet.extend_from_slice(&6u16.to_be_bytes());
        packet.extend_from_slice(&4u16.to_be_bytes());
        packet.extend_from_slice(&23u16.to_be_bytes());
        packet.extend_from_slice(&24u16.to_be_bytes());
        // Option 16: Vendor Class (PEN + length-prefixed vendor-class-data)
        let vendor = b"secret-vendor";
        packet.extend_from_slice(&16u16.to_be_bytes());
        packet.extend_from_slice(&((6 + vendor.len()) as u16).to_be_bytes());
        packet.extend_from_slice(&32473u32.to_be_bytes());
        packet.extend_from_slice(&(vendor.len() as u16).to_be_bytes());
        packet.extend_from_slice(vendor);
        // Option 39: Client FQDN
        let fqdn = b"\x00\x06client\x07example\x03com\x00";
        packet.extend_from_slice(&39u16.to_be_bytes());
        packet.extend_from_slice(&(fqdn.len() as u16).to_be_bytes());
        packet.extend_from_slice(fqdn);
        packet
    }
}

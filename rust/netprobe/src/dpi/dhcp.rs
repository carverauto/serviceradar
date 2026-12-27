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

/// Bounded local view for classification. Keep client ID and DUID metadata
/// separate from the public summary. `Debug` redacts identifying strings.
/// See [`crate::classifier::CaptureFlags`] for DHCP output restrictions.
#[derive(Clone, Eq, PartialEq)]
pub struct DhcpInternalObservation {
    pub summary: DhcpObservation,
    pub chaddr: Option<[u8; 6]>,
    pub client_id_type: Option<u8>,
    pub duid_type: Option<u16>,
    pub duid_enterprise_number: Option<u32>,
    pub vendor_class_enterprise_number: Option<u32>,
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
            .field("chaddr", &self.chaddr.as_ref().map(|_| "<redacted>"))
            .field("client_id_type", &self.client_id_type)
            .field("duid_type", &self.duid_type)
            .field("duid_enterprise_number", &self.duid_enterprise_number)
            .field(
                "vendor_class_enterprise_number",
                &self.vendor_class_enterprise_number,
            )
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

/// Parser limits. The public summary parsers keep their historical unbounded
/// behavior; classification parsing applies the strict Phase 1 bounds.
#[derive(Clone, Copy)]
struct ParseBounds {
    max_options: usize,
    max_prl_len: usize,
    classification: bool,
}

const SUMMARY_BOUNDS: ParseBounds = ParseBounds {
    max_options: usize::MAX,
    max_prl_len: usize::MAX,
    classification: false,
};

const CLASSIFICATION_BOUNDS: ParseBounds = ParseBounds {
    max_options: 64,
    max_prl_len: 64,
    classification: true,
};

pub fn parse_dhcpv4(payload: &[u8]) -> Option<DhcpObservation> {
    parse_dhcpv4_with(payload, SUMMARY_BOUNDS).map(|internal| internal.summary)
}

pub fn parse_dhcpv4_internal(payload: &[u8]) -> Option<DhcpInternalObservation> {
    parse_dhcpv4_with(bounded_slice(payload), CLASSIFICATION_BOUNDS)
        .map(|internal| withhold_prl_if_snapped(internal, payload))
}

/// A payload cut at the inspection ceiling may hide later request-list
/// entries, so its fingerprint is not exact and is withheld.
fn withhold_prl_if_snapped(
    mut internal: DhcpInternalObservation,
    payload: &[u8],
) -> DhcpInternalObservation {
    if bounded_slice(payload).len() < payload.len() {
        internal.summary.parameter_request_list.clear();
    }
    internal
}

fn parse_dhcpv4_with(payload: &[u8], bounds: ParseBounds) -> Option<DhcpInternalObservation> {
    if payload.len() < DHCPV4_MIN_LEN {
        return None;
    }
    if payload[DHCPV4_MAGIC_COOKIE_OFFSET..DHCPV4_OPTIONS_OFFSET] != DHCPV4_MAGIC_COOKIE {
        return None;
    }

    let hlen = payload[2];
    let chaddr = if bounds.classification && payload[1] == 1 && hlen == 6 {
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
    let mut prl_complete = true;
    let mut ended = false;

    while offset < payload.len() && seen_options < bounds.max_options {
        let code = payload[offset];
        offset += 1;

        match code {
            DHCP_PAD_OPTION => continue,
            DHCP_END_OPTION => {
                ended = true;
                break;
            }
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
                let room = bounds
                    .max_prl_len
                    .saturating_sub(summary.parameter_request_list.len());
                prl_complete &= value.len() <= room;
                summary
                    .parameter_request_list
                    .extend(value.iter().take(room).copied().map(u16::from));
            }
            DHCP_VENDOR_CLASS_OPTION => {
                summary.vendor_class_present = true;
                if bounds.classification {
                    vendor_class = sanitize_bytes(value, MAX_TOKEN_LEN);
                }
            }
            DHCP_OPTION_HOSTNAME if bounds.classification => {
                hostname = sanitize_bytes(value, MAX_TOKEN_LEN);
            }
            DHCP_CLIENT_ID_OPTION if bounds.classification => {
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
    if !ended && offset < payload.len() {
        prl_complete = false;
    }
    if bounds.classification && !prl_complete {
        summary.parameter_request_list.clear();
    }

    Some(DhcpInternalObservation {
        summary,
        chaddr,
        client_id_type,
        duid_type: None,
        duid_enterprise_number: None,
        vendor_class_enterprise_number: None,
        vendor_class,
        hostname,
    })
}

pub fn parse_dhcpv6(payload: &[u8]) -> Option<DhcpObservation> {
    parse_dhcpv6_with(payload, SUMMARY_BOUNDS).map(|internal| internal.summary)
}

pub fn parse_dhcpv6_internal(payload: &[u8]) -> Option<DhcpInternalObservation> {
    parse_dhcpv6_with(bounded_slice(payload), CLASSIFICATION_BOUNDS)
        .map(|internal| withhold_prl_if_snapped(internal, payload))
}

fn parse_dhcpv6_with(payload: &[u8], bounds: ParseBounds) -> Option<DhcpInternalObservation> {
    if payload.len() < 4 {
        return None;
    }
    let msg_code = payload[0];
    if bounds.classification && (msg_code == 0 || msg_code > 13) {
        return None;
    }

    let mut summary = DhcpObservation {
        message_type: Some(message_type(msg_code)),
        option_order: Vec::new(),
        parameter_request_list: Vec::new(),
        vendor_class_present: false,
    };
    let mut vendor_class = None;
    let mut duid_type = None;
    let mut duid_enterprise_number = None;
    let mut vendor_class_enterprise_number = None;
    let mut offset = 4usize;
    let mut seen_options = 0usize;
    let mut prl_complete = true;

    while offset + 4 <= payload.len() && seen_options < bounds.max_options {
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
            DHCPV6_OPTION_CLIENT_ID if bounds.classification => {
                duid_type = value
                    .get(..2)
                    .map(|kind| u16::from_be_bytes([kind[0], kind[1]]));
                duid_enterprise_number = match (duid_type, value.get(2..6)) {
                    (Some(2), Some(pen)) => {
                        Some(u32::from_be_bytes([pen[0], pen[1], pen[2], pen[3]]))
                    }
                    _ => None,
                };
            }
            DHCPV6_OPTION_ORO => {
                let remaining = bounds
                    .max_prl_len
                    .saturating_sub(summary.parameter_request_list.len());
                prl_complete &= value.len() % 2 == 0 && value.len() / 2 <= remaining;
                for chunk in value.as_chunks::<2>().0.iter().take(remaining) {
                    summary
                        .parameter_request_list
                        .push(u16::from_be_bytes(*chunk));
                }
            }
            DHCPV6_OPTION_VENDOR_CLASS => {
                summary.vendor_class_present = true;
                if bounds.classification {
                    let record = value.get(..6).and_then(|head| {
                        let class_len = usize::from(u16::from_be_bytes([head[4], head[5]]));
                        let class_bytes = value.get(6..6 + class_len)?;
                        Some((
                            u32::from_be_bytes([head[0], head[1], head[2], head[3]]),
                            class_bytes,
                        ))
                    });
                    vendor_class_enterprise_number = record.map(|(pen, _)| pen);
                    vendor_class = record
                        .and_then(|(_, class_bytes)| sanitize_bytes(class_bytes, MAX_TOKEN_LEN));
                }
            }
            _ => {}
        }
    }

    if offset < payload.len() {
        prl_complete = false;
    }
    if bounds.classification && !prl_complete {
        summary.parameter_request_list.clear();
    }

    Some(DhcpInternalObservation {
        summary,
        chaddr: None,
        client_id_type: None,
        duid_type,
        duid_enterprise_number,
        vendor_class_enterprise_number,
        vendor_class,
        hostname: None,
    })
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
        DhcpMessageType, SUMMARY_BOUNDS, parse_dhcpv4, parse_dhcpv4_internal, parse_dhcpv4_with,
        parse_dhcpv6, parse_dhcpv6_internal, parse_dhcpv6_with,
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
        assert!(!debug.contains("94, 0, 83, 16"));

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
        assert_eq!(obs.duid_enterprise_number, Some(32473));
        assert_eq!(obs.vendor_class_enterprise_number, Some(64496));
        assert_eq!(obs.vendor_class(), Some("secret-vendor"));
        assert_eq!(obs.hostname(), None);

        let debug = format!("{obs:?}");
        assert!(!debug.contains("secret-vendor"));
        assert!(!debug.contains("client.example.com"));

        for prefix_len in 0..packet.len() {
            let _ = parse_dhcpv6_internal(&packet[..prefix_len]);
        }
    }

    #[test]
    fn dhcpv6_enterprise_numbers_keep_their_source_in_either_option_order() {
        let header = [1u8, 0xaa, 0xbb, 0xcc];
        let duid = dhcpv6_option(
            1,
            &[&2u16.to_be_bytes()[..], &32473u32.to_be_bytes(), &[1, 2]],
        );
        let vclass = dhcpv6_option(
            16,
            &[&64496u32.to_be_bytes()[..], &4u16.to_be_bytes(), b"axis"],
        );
        for options in [[&duid, &vclass], [&vclass, &duid]] {
            let mut packet = header.to_vec();
            for option in options {
                packet.extend_from_slice(option);
            }
            let obs = parse_dhcpv6_internal(&packet).expect("valid DHCPv6 packet parses");
            assert_eq!(obs.duid_enterprise_number, Some(32473));
            assert_eq!(obs.vendor_class_enterprise_number, Some(64496));
            assert_eq!(obs.vendor_class(), Some("axis"));
        }
    }

    #[test]
    fn repeated_dhcpv6_options_never_pair_fields_from_different_records() {
        let header = [1u8, 0xaa, 0xbb, 0xcc];
        let good_class = dhcpv6_option(
            16,
            &[&32473u32.to_be_bytes()[..], &4u16.to_be_bytes(), b"axis"],
        );
        let overlong_class = dhcpv6_option(
            16,
            &[&64496u32.to_be_bytes()[..], &40u16.to_be_bytes(), b"ab"],
        );
        let enterprise_duid = dhcpv6_option(
            1,
            &[&2u16.to_be_bytes()[..], &32473u32.to_be_bytes(), &[1, 2]],
        );
        let llt_duid = dhcpv6_option(
            1,
            &[
                &1u16.to_be_bytes()[..],
                &[0, 1, 0, 0, 0, 0, 2, 0, 0x5e, 0, 0x53, 1],
            ],
        );
        let mut packet = header.to_vec();
        for option in [&good_class, &overlong_class, &enterprise_duid, &llt_duid] {
            packet.extend_from_slice(option);
        }
        let obs = parse_dhcpv6_internal(&packet).expect("valid DHCPv6 framing parses");
        assert_eq!(obs.vendor_class_enterprise_number, None);
        assert_eq!(obs.vendor_class(), None);
        assert_eq!(obs.duid_type, Some(1));
        assert_eq!(obs.duid_enterprise_number, None);

        let mut reversed = header.to_vec();
        for option in [&overlong_class, &good_class, &llt_duid, &enterprise_duid] {
            reversed.extend_from_slice(option);
        }
        let obs = parse_dhcpv6_internal(&reversed).expect("valid DHCPv6 framing parses");
        assert_eq!(obs.vendor_class_enterprise_number, Some(32473));
        assert_eq!(obs.vendor_class(), Some("axis"));
        assert_eq!(obs.duid_type, Some(2));
        assert_eq!(obs.duid_enterprise_number, Some(32473));
    }

    #[test]
    fn dhcpv6_short_vendor_class_is_not_read_as_raw_text() {
        let mut packet = vec![1u8, 0xaa, 0xbb, 0xcc];
        packet.extend_from_slice(&dhcpv6_option(16, &[b"axis"]));
        let obs = parse_dhcpv6_internal(&packet).expect("valid DHCPv6 framing parses");
        assert!(obs.summary.vendor_class_present);
        assert_eq!(obs.vendor_class(), None);
        assert_eq!(obs.vendor_class_enterprise_number, None);
    }

    #[test]
    fn summary_parsing_extracts_no_classification_fields() {
        let v4 = parse_dhcpv4_with(&dhcpv4_packet(), SUMMARY_BOUNDS).expect("parses");
        assert!(v4.summary.vendor_class_present);
        assert_eq!(v4.vendor_class(), None);
        assert_eq!(v4.hostname(), None);
        assert_eq!(v4.chaddr, None);
        assert_eq!(v4.client_id_type, None);

        let v6 = parse_dhcpv6_with(&dhcpv6_packet(), SUMMARY_BOUNDS).expect("parses");
        assert!(v6.summary.vendor_class_present);
        assert_eq!(v6.vendor_class(), None);
        assert_eq!(v6.duid_enterprise_number, None);
        assert_eq!(v6.vendor_class_enterprise_number, None);
    }

    #[test]
    fn public_parsers_keep_unbounded_summary_behavior() {
        let mut v4 = vec![0u8; 240];
        v4[0] = 1;
        v4[236..240].copy_from_slice(&[99, 130, 83, 99]);
        v4.extend_from_slice(&[53, 1, 1, 55, 65]);
        v4.extend(1u8..=65);
        v4.push(255);
        let summary = parse_dhcpv4(&v4).expect("valid DHCPv4 packet parses");
        assert_eq!(summary.parameter_request_list.len(), 65);
        let internal = parse_dhcpv4_internal(&v4).expect("valid DHCPv4 packet parses");
        assert!(internal.summary.parameter_request_list.is_empty());

        let mut v6 = vec![99u8, 0xaa, 0xbb, 0xcc];
        v6.extend_from_slice(&dhcpv6_option(6, &[&23u16.to_be_bytes()[..]]));
        let summary = parse_dhcpv6(&v6).expect("public parser accepts any message code");
        assert_eq!(summary.message_type, Some(DhcpMessageType::Other(99)));
        assert!(parse_dhcpv6_internal(&v6).is_none());
    }

    #[test]
    fn classification_withholds_request_lists_beyond_the_budget() {
        let mut v4 = vec![0u8; 240];
        v4[0] = 1;
        v4[236..240].copy_from_slice(&[99, 130, 83, 99]);
        v4.extend_from_slice(&[53, 1, 1]);
        for fragment in [1u8..=40, 41u8..=80] {
            v4.extend_from_slice(&[55, 40]);
            v4.extend(fragment);
        }
        v4.push(255);
        assert!(
            parse_dhcpv4_internal(&v4)
                .expect("parses")
                .summary
                .parameter_request_list
                .is_empty()
        );
        assert_eq!(
            parse_dhcpv4(&v4)
                .expect("parses")
                .parameter_request_list
                .len(),
            80
        );

        let oro: Vec<u8> = (1u16..=40).flat_map(u16::to_be_bytes).collect();
        let mut v6 = vec![1u8, 0xaa, 0xbb, 0xcc];
        v6.extend_from_slice(&dhcpv6_option(6, &[&oro]));
        v6.extend_from_slice(&dhcpv6_option(6, &[&oro]));
        assert!(
            parse_dhcpv6_internal(&v6)
                .expect("parses")
                .summary
                .parameter_request_list
                .is_empty()
        );

        let mut odd_oro = vec![1u8, 0xaa, 0xbb, 0xcc];
        odd_oro.extend_from_slice(&dhcpv6_option(6, &[&[0x00, 0x17, 0x00]]));
        assert!(
            parse_dhcpv6_internal(&odd_oro)
                .expect("parses")
                .summary
                .parameter_request_list
                .is_empty()
        );
        assert_eq!(
            parse_dhcpv6(&odd_oro)
                .expect("parses")
                .parameter_request_list,
            vec![23]
        );
        for trailing in 1..=3usize {
            let mut short_tail = vec![1u8, 0xaa, 0xbb, 0xcc];
            short_tail.extend_from_slice(&dhcpv6_option(6, &[&23u16.to_be_bytes()]));
            short_tail.extend_from_slice(&[0x00, 0x06, 0x00][..trailing]);
            assert!(
                parse_dhcpv6_internal(&short_tail)
                    .expect("parses")
                    .summary
                    .parameter_request_list
                    .is_empty(),
                "trailing={trailing}"
            );
            assert_eq!(
                parse_dhcpv6(&short_tail)
                    .expect("parses")
                    .parameter_request_list,
                vec![23],
                "trailing={trailing}"
            );
        }

        let mut exactly_64 = vec![0u8; 240];
        exactly_64[0] = 1;
        exactly_64[236..240].copy_from_slice(&[99, 130, 83, 99]);
        exactly_64.extend_from_slice(&[53, 1, 1, 55, 64]);
        exactly_64.extend(1u8..=64);
        exactly_64.push(255);
        assert_eq!(
            parse_dhcpv4_internal(&exactly_64)
                .expect("parses")
                .summary
                .parameter_request_list
                .len(),
            64
        );

        let mut many_options = vec![0u8; 240];
        many_options[0] = 1;
        many_options[236..240].copy_from_slice(&[99, 130, 83, 99]);
        many_options.extend_from_slice(&[53, 1, 1, 55, 2, 1, 3]);
        for _ in 0..70 {
            many_options.extend_from_slice(&[250, 0]);
        }
        many_options.extend_from_slice(&[55, 1, 6, 255]);
        assert!(
            parse_dhcpv4_internal(&many_options)
                .expect("parses")
                .summary
                .parameter_request_list
                .is_empty()
        );
        assert_eq!(
            parse_dhcpv6(&v6)
                .expect("parses")
                .parameter_request_list
                .len(),
            80
        );
    }

    fn dhcpv6_option(code: u16, parts: &[&[u8]]) -> Vec<u8> {
        let len: usize = parts.iter().map(|part| part.len()).sum();
        let mut out = code.to_be_bytes().to_vec();
        out.extend_from_slice(&(len as u16).to_be_bytes());
        for part in parts {
            out.extend_from_slice(part);
        }
        out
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
        packet.extend_from_slice(&64496u32.to_be_bytes());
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

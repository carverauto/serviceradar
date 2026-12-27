//! Clean-room passive PROFINET DCP dissector (L2 EtherType `0x8892`).
//!
//! Gated by an explicit per-interface allowlist (`is_interface_allowed`) so
//! L2 inspection never activates globally. Validates FrameID (`0xFEFC..=0xFEFF`),
//! DCP service header, and bounded TLV blocks (Vendor/Device ID, Device Vendor
//! Value, Device Role bitmask).
//!
//! `NameOfStation` (option `0x02`, suboption `0x02`) is skipped before copying
//! unless `capture_name_of_station` is explicitly enabled (default `false`).

use crate::dpi::ot::{OtRole, read_u16_be, sanitize_ascii_field};
use crate::dpi::text_headers::bounded_slice;

pub const PROFINET_ETHERTYPE: u16 = 0x8892;
const MAX_DCP_BLOCKS: usize = 16;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ProfinetDcpObservation {
    pub source_mac: [u8; 6],
    pub frame_id: u16,
    pub service_id: u8,
    pub is_response: bool,
    pub vendor_id: Option<u16>,
    pub device_id: Option<u16>,
    pub device_type: Option<String>,
    pub device_role_bits: Option<u8>,
    pub role: OtRole,
    pub name_of_station: Option<String>,
}

/// Parse a raw Ethernet frame only if `interface_name` is explicitly listed in
/// `allowed_interfaces`.
pub fn parse_profinet_dcp_ethernet(
    frame: &[u8],
    interface_name: &str,
    allowed_interfaces: &[String],
    capture_name_of_station: bool,
) -> Option<ProfinetDcpObservation> {
    if !allowed_interfaces
        .iter()
        .any(|allowed| allowed.eq_ignore_ascii_case(interface_name.trim()))
    {
        return None;
    }

    let slice = bounded_slice(frame);
    if slice.len() < 14 {
        return None;
    }
    let source_mac: [u8; 6] = slice[6..12].try_into().ok()?;
    let mut ethertype = read_u16_be(slice, 12)?;
    let mut payload_offset = 14usize;
    // Handle single 802.1Q VLAN tag.
    if ethertype == 0x8100 {
        ethertype = read_u16_be(slice, 16)?;
        payload_offset = 18;
    }
    if ethertype != PROFINET_ETHERTYPE {
        return None;
    }

    parse_profinet_dcp_payload(
        slice.get(payload_offset..)?,
        source_mac,
        capture_name_of_station,
    )
}

pub fn parse_profinet_dcp_payload(
    payload: &[u8],
    source_mac: [u8; 6],
    capture_name_of_station: bool,
) -> Option<ProfinetDcpObservation> {
    let slice = bounded_slice(payload);
    // 2 FrameID + 1 ServiceID + 1 ServiceType + 4 XID + 2 ResponseDelay + 2 DCPDataLength = 12
    if slice.len() < 12 {
        return None;
    }

    let frame_id = read_u16_be(slice, 0)?;
    if !(0xfefc..=0xfeff).contains(&frame_id) {
        return None;
    }

    let service_id = slice[2];
    let service_type = slice[3];
    if !matches!(service_id, 0x03..=0x06) || !matches!(service_type, 0x00 | 0x01 | 0x05) {
        return None;
    }
    let is_response = service_type == 0x01 || service_type == 0x05;

    let data_len = usize::from(read_u16_be(slice, 10)?);
    let data_end = 12usize.checked_add(data_len)?;
    if data_end > slice.len() {
        return None;
    }

    let mut obs = ProfinetDcpObservation {
        source_mac,
        frame_id,
        service_id,
        is_response,
        vendor_id: None,
        device_id: None,
        device_type: None,
        device_role_bits: None,
        role: if is_response {
            OtRole::Server
        } else {
            OtRole::Client
        },
        name_of_station: None,
    };

    let mut offset = 12usize;
    for _ in 0..MAX_DCP_BLOCKS {
        if offset + 4 > data_end {
            break;
        }
        let option = slice[offset];
        let suboption = slice[offset + 1];
        let block_len = usize::from(read_u16_be(slice, offset + 2)?);
        let val_start = offset.checked_add(4)?;
        let val_end = val_start.checked_add(block_len)?;
        if val_end > data_end {
            break;
        }
        let val = slice.get(val_start..val_end)?;
        // DCP blocks are padded to 16-bit alignment.
        offset = val_end.checked_add(block_len & 1)?;

        if option == 0x02 {
            match suboption {
                0x01 => obs.device_type = sanitize_ascii_field(val),
                0x02 if capture_name_of_station => {
                    obs.name_of_station = sanitize_ascii_field(val);
                }
                0x03 if val.len() >= 4 => {
                    obs.vendor_id = read_u16_be(val, 0);
                    obs.device_id = read_u16_be(val, 2);
                }
                0x04 if !val.is_empty() => {
                    // BlockInfo (2) + DeviceRoleDetails (1) + Reserved (1) when len == 4,
                    // or bare 2-byte/1-byte details depending on response block variant.
                    let role_byte = if val.len() >= 4 { val[2] } else { val[0] };
                    obs.device_role_bits = Some(role_byte);
                    obs.role = if role_byte & 0x02 != 0 || role_byte & 0x08 != 0 {
                        OtRole::Client
                    } else if role_byte & 0x01 != 0 {
                        OtRole::Server
                    } else {
                        obs.role
                    };
                }
                _ => {}
            }
        }
    }

    Some(obs)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_dcp_identify_response_eth(name_of_station: &[u8], role_byte: u8) -> Vec<u8> {
        let mut blocks = Vec::new();
        // (0x02, 0x01) DeviceVendorValue
        let vendor_val = b"ExampleIO-200";
        blocks.extend_from_slice(&[0x02, 0x01, 0x00, vendor_val.len() as u8]);
        blocks.extend_from_slice(vendor_val);
        if vendor_val.len() & 1 == 1 {
            blocks.push(0);
        }
        // (0x02, 0x02) NameOfStation
        blocks.extend_from_slice(&[0x02, 0x02, 0x00, name_of_station.len() as u8]);
        blocks.extend_from_slice(name_of_station);
        if name_of_station.len() & 1 == 1 {
            blocks.push(0);
        }
        // (0x02, 0x03) DeviceID
        blocks.extend_from_slice(&[0x02, 0x03, 0x00, 0x04, 0x00, 0x2a, 0x01, 0x05]);
        // (0x02, 0x04) DeviceRole (BlockInfo 2B + Role 1B + Reserved 1B)
        blocks.extend_from_slice(&[0x02, 0x04, 0x00, 0x04, 0x00, 0x00, role_byte, 0x00]);

        let mut dcp = vec![0xfe, 0xff, 0x05, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00];
        dcp.extend_from_slice(&(blocks.len() as u16).to_be_bytes());
        dcp.extend_from_slice(&blocks);

        let mut eth = vec![
            0x01, 0x0e, 0xcf, 0x00, 0x00, 0x00, // dst multicast
            0x00, 0x00, 0x5e, 0x00, 0x53, 0x44, // src synthetic MAC
            0x88, 0x92, // PROFINET EtherType
        ];
        eth.extend_from_slice(&dcp);
        eth
    }

    #[test]
    fn enforces_interface_allowlist_and_withholds_name_of_station() {
        let frame = build_dcp_identify_response_eth(b"station-secret-01", 0x01);
        let allowed = vec!["eth1".to_owned()];

        assert!(parse_profinet_dcp_ethernet(&frame, "eth0", &allowed, false).is_none());

        let obs = parse_profinet_dcp_ethernet(&frame, "eth1", &allowed, false)
            .expect("allowlisted interface parses");
        assert!(obs.is_response);
        assert_eq!(obs.source_mac, [0x00, 0x00, 0x5e, 0x00, 0x53, 0x44]);
        assert_eq!(obs.vendor_id, Some(0x002a));
        assert_eq!(obs.device_id, Some(0x0105));
        assert_eq!(obs.device_type.as_deref(), Some("ExampleIO-200"));
        assert_eq!(obs.device_role_bits, Some(0x01));
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.name_of_station, None);
        assert!(!format!("{obs:?}").contains("station-secret-01"));

        let opted = parse_profinet_dcp_ethernet(&frame, "eth1", &allowed, true)
            .expect("opted-in station name parses");
        assert_eq!(opted.name_of_station.as_deref(), Some("station-secret-01"));

        for prefix_len in 0..frame.len() {
            let _ = parse_profinet_dcp_ethernet(&frame[..prefix_len], "eth1", &allowed, false);
        }
    }

    #[test]
    fn rejects_non_profinet_ethertype_and_bad_frame_id() {
        let allowed = vec!["eth1".to_owned()];
        let mut frame = build_dcp_identify_response_eth(b"line1", 0x01);
        frame[13] = 0x00; // EtherType 0x8800
        assert!(parse_profinet_dcp_ethernet(&frame, "eth1", &allowed, false).is_none());
        assert!(
            parse_profinet_dcp_payload(
                &[0x00, 0x01, 0x05, 0x01, 0, 0, 0, 1, 0, 0, 0, 0],
                [0; 6],
                false
            )
            .is_none()
        );
    }
}

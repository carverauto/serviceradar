//! Clean-room passive ANSI/CEA-852 / LonWorks dissector (`udp/1628,1629`, #3452).
//!
//! Validates the 20-byte CEA-852 CN/IP common header (`length`, `version`,
//! `packet_type`, `ext_hdr_size` in 32-bit words, bounds check), and for Data
//! Packets (`0x01`) checks the encapsulated LonTalk (EIA-709.1) NPDU byte
//! framing to infer BMS/LonWorks node vs configuration-server/router role.

use crate::dpi::ot::{OtRole, read_u16_be};
use crate::dpi::text_headers::bounded_slice;

const CEA852_HEADER_LEN: usize = 20;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Cea852Observation {
    pub version: u8,
    pub packet_type: u8,
    pub has_lontalk_npdu: bool,
    pub role: OtRole,
}

pub fn parse_cea852_lonworks(payload: &[u8]) -> Option<Cea852Observation> {
    let slice = bounded_slice(payload);
    if slice.len() < CEA852_HEADER_LEN {
        return None;
    }

    let length = usize::from(read_u16_be(slice, 0)?);
    if length < CEA852_HEADER_LEN || length > slice.len() {
        return None;
    }

    let version = slice[2];
    if !matches!(version, 0x01 | 0x02) {
        return None;
    }

    let packet_type = slice[3];
    if !is_valid_packet_type(packet_type) {
        return None;
    }

    let ext_hdr_words = usize::from(slice[4]);
    let ext_hdr_bytes = ext_hdr_words.checked_mul(4)?;
    let payload_offset = CEA852_HEADER_LEN.checked_add(ext_hdr_bytes)?;
    if payload_offset > length {
        return None;
    }

    let inner = slice.get(payload_offset..length)?;
    let has_lontalk_npdu = if packet_type == 0x01 {
        // Require a minimal valid LonTalk NPDU header (version bits 5..4 == 0).
        let &npdu_hdr = inner.first()?;
        if (npdu_hdr >> 4) & 0x03 != 0 || inner.len() < 3 {
            return None;
        }
        true
    } else {
        false
    };

    let role = match packet_type {
        0x02 | 0x03 | 0x05 | 0x07 | 0x08 | 0x7f => OtRole::Server,
        0x04 | 0x09..=0x0d => OtRole::Client,
        _ => OtRole::Unknown,
    };

    Some(Cea852Observation {
        version,
        packet_type,
        has_lontalk_npdu,
        role,
    })
}

fn is_valid_packet_type(packet_type: u8) -> bool {
    matches!(packet_type, 0x01..=0x0d | 0x60..=0x7f)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_cea852_packet(
        version: u8,
        packet_type: u8,
        ext_hdr_words: u8,
        body: &[u8],
    ) -> Vec<u8> {
        let ext_len = usize::from(ext_hdr_words) * 4;
        let total = (CEA852_HEADER_LEN + ext_len + body.len()) as u16;
        let mut pkt = Vec::with_capacity(total as usize);
        pkt.extend_from_slice(&total.to_be_bytes());
        pkt.push(version);
        pkt.push(packet_type);
        pkt.push(ext_hdr_words);
        pkt.push(0x00); // protocol flags
        pkt.push(0x00); // vendor code
        pkt.push(0x00); // reserved
        pkt.extend_from_slice(&0x0000_0001u32.to_be_bytes()); // session id
        pkt.extend_from_slice(&0x0000_0002u32.to_be_bytes()); // sequence number
        pkt.extend_from_slice(&0x0000_1234u32.to_be_bytes()); // timestamp
        pkt.resize(CEA852_HEADER_LEN + ext_len, 0);
        pkt.extend_from_slice(body);
        pkt
    }

    #[test]
    fn parses_data_packet_and_config_roles() {
        // Data packet with minimal LonTalk NPDU (version bits 0, addr fmt, domain len)
        let data_pkt = build_cea852_packet(0x01, 0x01, 0, &[0x01, 0x00, 0x02, 0x03]);
        let obs = parse_cea852_lonworks(&data_pkt).expect("data packet parses");
        assert_eq!(obs.version, 1);
        assert_eq!(obs.packet_type, 0x01);
        assert!(obs.has_lontalk_npdu);
        assert_eq!(obs.role, OtRole::Unknown);

        // Device Config response (server/router) with 12-byte extended header
        let cfg_pkt = build_cea852_packet(0x02, 0x02, 3, &[0x00, 0x00]);
        let obs = parse_cea852_lonworks(&cfg_pkt).expect("config packet parses");
        assert_eq!(obs.version, 2);
        assert_eq!(obs.role, OtRole::Server);

        // Device Registration request (client/node)
        let reg_pkt = build_cea852_packet(0x01, 0x04, 0, &[0x00; 8]);
        let obs = parse_cea852_lonworks(&reg_pkt).expect("registration parses");
        assert_eq!(obs.role, OtRole::Client);

        for prefix_len in 0..data_pkt.len() {
            let _ = parse_cea852_lonworks(&data_pkt[..prefix_len]);
        }
    }

    #[test]
    fn rejects_invalid_header_and_port_only_noise() {
        assert!(parse_cea852_lonworks(b"not cea852 lonworks traffic").is_none());
        let bad_ver = build_cea852_packet(0x09, 0x01, 0, &[0x01, 0x00, 0x02]);
        assert!(parse_cea852_lonworks(&bad_ver).is_none());
        let mut bad_ext = build_cea852_packet(0x01, 0x02, 0, &[]);
        bad_ext[4] = 0x7f; // ext header size exceeds packet length
        assert!(parse_cea852_lonworks(&bad_ext).is_none());
    }
}

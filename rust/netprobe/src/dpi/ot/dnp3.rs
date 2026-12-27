//! Clean-room passive DNP3 dissector (`tcp/20000`, `udp/20000`, IEEE 1815).
//!
//! Validates start bytes (`0x05 0x64`), minimum header length (`>= 5`),
//! data-link control byte, and IEEE 1815 **CRC-16/DNP** header check
//! (normal polynomial `0x3D65`, reflected `0xA6BC`, init `0x0000`,
//! final XOR `0xFFFF`, transmitted little-endian).

use crate::dpi::ot::{OtRole, read_u16_le};
use crate::dpi::text_headers::bounded_slice;

const DNP3_HEADER_LEN: usize = 10;
const DNP3_CRC_POLY_REFLECTED: u16 = 0xa6bc;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Dnp3Observation {
    pub is_master: bool,
    pub is_primary: bool,
    pub link_function_code: u8,
    pub app_function_code: Option<u8>,
    pub role: OtRole,
}

pub fn parse_dnp3(payload: &[u8]) -> Option<Dnp3Observation> {
    let slice = bounded_slice(payload);
    if slice.len() < DNP3_HEADER_LEN || slice[0] != 0x05 || slice[1] != 0x64 {
        return None;
    }

    let length = slice[2];
    if length < 5 {
        return None;
    }

    let expected_crc = read_u16_le(slice, 8)?;
    if crc16_dnp(&slice[..8]) != expected_crc {
        return None;
    }

    let control = slice[3];
    let is_master = control & 0x80 != 0; // DIR bit
    let is_primary = control & 0x40 != 0; // PRM bit
    let link_function_code = control & 0x0f;
    if !valid_link_fc(is_primary, link_function_code) {
        return None;
    }

    let app_function_code = parse_first_block_app_fc(slice, length);
    let role = if is_master {
        OtRole::Client
    } else {
        OtRole::Server
    };

    Some(Dnp3Observation {
        is_master,
        is_primary,
        link_function_code,
        app_function_code,
        role,
    })
}

fn valid_link_fc(is_primary: bool, fc: u8) -> bool {
    if is_primary {
        matches!(fc, 0x00 | 0x01 | 0x02 | 0x03 | 0x04 | 0x09)
    } else {
        matches!(fc, 0x00 | 0x01 | 0x0b | 0x0e | 0x0f)
    }
}

/// Extract application function code only after verifying the first data
/// block's CRC-16/DNP.
fn parse_first_block_app_fc(slice: &[u8], length: u8) -> Option<u8> {
    let user_bytes = usize::from(length).checked_sub(5)?;
    if user_bytes < 3 {
        return None;
    }
    let block_len = user_bytes.min(16);
    let block_start = DNP3_HEADER_LEN;
    let block_end = block_start.checked_add(block_len)?;
    let crc_end = block_end.checked_add(2)?;
    let block = slice.get(block_start..block_end)?;
    let expected = read_u16_le(slice, block_end)?;
    if crc_end > slice.len() || crc16_dnp(block) != expected {
        return None;
    }
    // block[0] = transport header, block[1] = app control, block[2] = app FC
    Some(block[2])
}

/// Compute CRC-16/DNP (reflected polynomial `0xA6BC`, init `0x0000`, xorout `0xFFFF`).
pub fn crc16_dnp(data: &[u8]) -> u16 {
    let mut crc: u16 = 0x0000;
    for &byte in data {
        crc ^= u16::from(byte);
        for _ in 0..8 {
            if crc & 1 != 0 {
                crc = (crc >> 1) ^ DNP3_CRC_POLY_REFLECTED;
            } else {
                crc >>= 1;
            }
        }
    }
    !crc
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crc16_dnp_matches_standard_check_vector() {
        assert_eq!(crc16_dnp(b"123456789"), 0xea82);
    }

    fn build_dnp3_frame(control: u8, dst: u16, src: u16, user_data: &[u8]) -> Vec<u8> {
        let len = (5 + user_data.len()) as u8;
        let mut frame = vec![0x05, 0x64, len, control];
        frame.extend_from_slice(&dst.to_le_bytes());
        frame.extend_from_slice(&src.to_le_bytes());
        let hdr_crc = crc16_dnp(&frame);
        frame.extend_from_slice(&hdr_crc.to_le_bytes());
        for chunk in user_data.chunks(16) {
            frame.extend_from_slice(chunk);
            frame.extend_from_slice(&crc16_dnp(chunk).to_le_bytes());
        }
        frame
    }

    #[test]
    fn parses_master_and_outstation_frames_with_crc_verification() {
        // Master (DIR=1, PRM=1, FC=4 UNCONFIRMED_USER_DATA), app FC=1 (READ)
        let master = build_dnp3_frame(0xc4, 1, 100, &[0xc0, 0xc0, 0x01]);
        let obs = parse_dnp3(&master).expect("master frame parses");
        assert!(obs.is_master);
        assert_eq!(obs.role, OtRole::Client);
        assert_eq!(obs.link_function_code, 4);
        assert_eq!(obs.app_function_code, Some(1));

        // Outstation (DIR=0, PRM=1, FC=4), app FC=129 (RESPONSE)
        let outstation = build_dnp3_frame(0x44, 100, 1, &[0xc0, 0xc0, 0x81, 0x00, 0x00]);
        let obs = parse_dnp3(&outstation).expect("outstation frame parses");
        assert!(!obs.is_master);
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.app_function_code, Some(0x81));

        for prefix_len in 0..master.len() {
            let _ = parse_dnp3(&master[..prefix_len]);
        }
    }

    #[test]
    fn rejects_bad_crc_and_port_only_noise() {
        let mut frame = build_dnp3_frame(0xc4, 1, 100, &[]);
        frame[9] ^= 0xff; // corrupt header CRC
        assert!(parse_dnp3(&frame).is_none());
        assert!(parse_dnp3(b"not dnp3 payload").is_none());
    }
}

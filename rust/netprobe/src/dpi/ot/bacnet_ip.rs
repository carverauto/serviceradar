//! Clean-room passive BACnet/IP dissector (`udp/47808`, ASHRAE 135).
//!
//! Validates BVLC (`0x81`), NPDU (`version == 0x01`), and APDU framing for
//! `Who-Is`, `I-Am`, `ReadProperty`, and `ReadPropertyAck`, extracting ASHRAE
//! Vendor ID, Object Type, Model Name, Firmware Revision, and Application
//! Software Version without copying unrelated payload bytes.

use crate::classifier::ModelState;
use crate::dpi::ot::{OtRole, read_u16_be, read_u32_be, sanitize_ascii_field};
use crate::dpi::text_headers::bounded_slice;

const BVLC_TYPE_BACNET_IP: u8 = 0x81;
const BVLC_FORWARDED_NPDU: u8 = 0x04;
const NPDU_VERSION: u8 = 0x01;

const PROP_APP_SOFTWARE_VERSION: u32 = 12;
const PROP_FIRMWARE_REVISION: u32 = 44;
const PROP_MODEL_NAME: u32 = 70;
const PROP_VENDOR_IDENTIFIER: u32 = 120;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BacnetObservation {
    pub service: &'static str,
    pub role: OtRole,
    pub vendor_id: Option<u32>,
    pub object_type: Option<u16>,
    pub model_hint: ModelState,
    pub firmware_version: Option<String>,
}

pub fn parse_bacnet_ip(payload: &[u8]) -> Option<BacnetObservation> {
    let slice = bounded_slice(payload);
    if slice.len() < 4 || slice[0] != BVLC_TYPE_BACNET_IP {
        return None;
    }

    let bvlc_func = slice[1];
    if bvlc_func > 0x0c {
        return None;
    }
    let bvlc_len = usize::from(read_u16_be(slice, 2)?);
    if bvlc_len < 4 || bvlc_len > slice.len() {
        return None;
    }

    let npdu_start = if bvlc_func == BVLC_FORWARDED_NPDU {
        10usize
    } else {
        4usize
    };
    let npdu = slice.get(npdu_start..bvlc_len)?;
    let apdu = skip_npdu(npdu)?;
    let first = *apdu.first()?;
    let pdu_type = first & 0xf0;

    match pdu_type {
        // Unconfirmed-Request-PDU
        0x10 => {
            let service_choice = *apdu.get(1)?;
            let body = apdu.get(2..)?;
            match service_choice {
                0x08 => Some(BacnetObservation {
                    service: "who_is",
                    role: OtRole::Client,
                    vendor_id: None,
                    object_type: None,
                    model_hint: ModelState::Unseen,
                    firmware_version: None,
                }),
                0x00 => parse_i_am(body),
                _ => None,
            }
        }
        // Confirmed-Request-PDU
        0x00 => {
            if apdu.len() < 4 {
                return None;
            }
            let segmented = first & 0x08 != 0;
            let service_idx = if segmented { 5 } else { 3 };
            let service_choice = *apdu.get(service_idx)?;
            match service_choice {
                0x0c => Some(BacnetObservation {
                    service: "read_property",
                    role: OtRole::Client,
                    vendor_id: None,
                    object_type: None,
                    model_hint: ModelState::Unseen,
                    firmware_version: None,
                }),
                0x0e => Some(BacnetObservation {
                    service: "read_property_multiple",
                    role: OtRole::Client,
                    vendor_id: None,
                    object_type: None,
                    model_hint: ModelState::Unseen,
                    firmware_version: None,
                }),
                _ => None,
            }
        }
        // Complex-ACK-PDU
        0x30 => {
            let segmented = first & 0x08 != 0;
            let service_idx = if segmented { 4 } else { 2 };
            let service_choice = *apdu.get(service_idx)?;
            match service_choice {
                0x0c => {
                    let body = apdu.get(service_idx.checked_add(1)?..)?;
                    parse_read_property_ack(body)
                }
                0x0e => Some(BacnetObservation {
                    service: "read_property_multiple_ack",
                    role: OtRole::Server,
                    vendor_id: None,
                    object_type: None,
                    model_hint: ModelState::Unseen,
                    firmware_version: None,
                }),
                _ => None,
            }
        }
        _ => None,
    }
}

fn skip_npdu(npdu: &[u8]) -> Option<&[u8]> {
    if npdu.len() < 2 || npdu[0] != NPDU_VERSION {
        return None;
    }
    let control = npdu[1];
    // Bit 7 set = network layer message (no APDU).
    if control & 0x80 != 0 {
        return None;
    }
    let mut offset = 2usize;
    if control & 0x20 != 0 {
        // DNET (2) + DLEN (1) + DADR (DLEN)
        let dlen = usize::from(*npdu.get(offset.checked_add(2)?)?);
        offset = offset.checked_add(3)?.checked_add(dlen)?;
    }
    if control & 0x08 != 0 {
        // SNET (2) + SLEN (1) + SADR (SLEN)
        let slen = usize::from(*npdu.get(offset.checked_add(2)?)?);
        offset = offset.checked_add(3)?.checked_add(slen)?;
    }
    if control & 0x20 != 0 {
        // Hop count
        offset = offset.checked_add(1)?;
    }
    let apdu = npdu.get(offset..)?;
    (!apdu.is_empty()).then_some(apdu)
}

fn parse_i_am(body: &[u8]) -> Option<BacnetObservation> {
    // ObjectIdentifier (application tag 12, len 4 -> 0xC4)
    let (obj_id_bytes, next) = read_tag_value(body, 0, 0x0c, false)?;
    if obj_id_bytes.len() != 4 {
        return None;
    }
    let obj_id = read_u32_be(obj_id_bytes, 0)?;
    let object_type = ((obj_id >> 22) & 0x03ff) as u16;

    // Max APDU length accepted (application unsigned tag 2)
    let (_, next) = read_tag_value(body, next, 0x02, false)?;
    // Segmentation supported (application enumerated tag 9)
    let (_, next) = read_tag_value(body, next, 0x09, false)?;
    // Vendor ID (application unsigned tag 2)
    let (vendor_bytes, _) = read_tag_value(body, next, 0x02, false)?;
    let vendor_id = decode_uint_be(vendor_bytes)?;

    Some(BacnetObservation {
        service: "i_am",
        role: OtRole::Server,
        vendor_id: Some(vendor_id),
        object_type: Some(object_type),
        model_hint: ModelState::Unseen,
        firmware_version: None,
    })
}

fn parse_read_property_ack(body: &[u8]) -> Option<BacnetObservation> {
    // Context [0] objectIdentifier
    let (obj_bytes, next) = read_tag_value(body, 0, 0, true)?;
    if obj_bytes.len() != 4 {
        return None;
    }
    let obj_id = read_u32_be(obj_bytes, 0)?;
    let object_type = ((obj_id >> 22) & 0x03ff) as u16;

    // Context [1] propertyIdentifier
    let (prop_bytes, mut offset) = read_tag_value(body, next, 1, true)?;
    let prop_id = decode_uint_be(prop_bytes)?;

    // Optional context [2] propertyArrayIndex
    if body
        .get(offset)
        .is_some_and(|&b| (b >> 4) == 2 && (b & 0x08) != 0 && (b & 0x07) < 6)
    {
        let (_, after_idx) = read_tag_value(body, offset, 2, true)?;
        offset = after_idx;
    }

    // Opening tag [3] = 0x3E
    if body.get(offset) != Some(&0x3e) {
        return None;
    }
    offset = offset.checked_add(1)?;

    let mut vendor_id = None;
    let mut model_hint = ModelState::Unseen;
    let mut firmware_version = None;

    match prop_id {
        PROP_VENDOR_IDENTIFIER => {
            let (val, _) = read_tag_value(body, offset, 0x02, false)?;
            vendor_id = decode_uint_be(val);
        }
        PROP_MODEL_NAME => {
            let (val, _) = read_tag_value(body, offset, 0x07, false)?;
            if let Some(model) = decode_char_string(val) {
                model_hint.add(&model);
            }
        }
        PROP_FIRMWARE_REVISION | PROP_APP_SOFTWARE_VERSION => {
            let (val, _) = read_tag_value(body, offset, 0x07, false)?;
            firmware_version = decode_char_string(val);
        }
        _ => {}
    }

    Some(BacnetObservation {
        service: "read_property_ack",
        role: OtRole::Server,
        vendor_id,
        object_type: Some(object_type),
        model_hint,
        firmware_version,
    })
}

fn read_tag_value(
    slice: &[u8],
    offset: usize,
    expected_tag: u8,
    context_specific: bool,
) -> Option<(&[u8], usize)> {
    let header = *slice.get(offset)?;
    let tag_num = header >> 4;
    let is_context = header & 0x08 != 0;
    let lvt = header & 0x07;
    if tag_num != expected_tag || is_context != context_specific || lvt >= 6 {
        return None;
    }
    let mut cursor = offset.checked_add(1)?;
    let len = if lvt == 5 {
        let first_ext = *slice.get(cursor)?;
        cursor = cursor.checked_add(1)?;
        match first_ext {
            254 => {
                let v = usize::from(read_u16_be(slice, cursor)?);
                cursor = cursor.checked_add(2)?;
                v
            }
            255 => {
                let v = read_u32_be(slice, cursor)? as usize;
                cursor = cursor.checked_add(4)?;
                v
            }
            n => usize::from(n),
        }
    } else {
        usize::from(lvt)
    };
    let end = cursor.checked_add(len)?;
    let val = slice.get(cursor..end)?;
    Some((val, end))
}

fn decode_uint_be(bytes: &[u8]) -> Option<u32> {
    if bytes.is_empty() || bytes.len() > 4 {
        return None;
    }
    let mut acc = 0u32;
    for &b in bytes {
        acc = (acc << 8) | u32::from(b);
    }
    Some(acc)
}

fn decode_char_string(bytes: &[u8]) -> Option<String> {
    let (&charset, text) = bytes.split_first()?;
    // 0x00 = ISO 10646 (UTF-8) / ANSI X3.4
    if charset != 0x00 {
        return None;
    }
    sanitize_ascii_field(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wrap_bvlc(apdu: &[u8]) -> Vec<u8> {
        let len = (4 + 2 + apdu.len()) as u16;
        let mut pkt = vec![0x81, 0x0a];
        pkt.extend_from_slice(&len.to_be_bytes());
        pkt.extend_from_slice(&[0x01, 0x00]); // NPDU v1, no DNET/SNET
        pkt.extend_from_slice(apdu);
        pkt
    }

    #[test]
    fn parses_i_am_and_who_is() {
        // I-Am: device object 8, instance 100, max APDU 1476, segmentation none (3), vendor 999
        let i_am = wrap_bvlc(&[
            0x10, 0x00, // Unconfirmed I-Am
            0xc4, 0x02, 0x00, 0x00, 0x64, // Object ID (device:100)
            0x22, 0x05, 0xc4, // Max APDU 1476
            0x91, 0x03, // Segmentation: none
            0x22, 0x03, 0xe7, // Vendor ID 999
        ]);
        let obs = parse_bacnet_ip(&i_am).expect("I-Am parses");
        assert_eq!(obs.service, "i_am");
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.object_type, Some(8));
        assert_eq!(obs.vendor_id, Some(999));

        let who_is = wrap_bvlc(&[0x10, 0x08]);
        let obs = parse_bacnet_ip(&who_is).expect("Who-Is parses");
        assert_eq!(obs.service, "who_is");
        assert_eq!(obs.role, OtRole::Client);

        for prefix_len in 0..i_am.len() {
            let _ = parse_bacnet_ip(&i_am[..prefix_len]);
        }
    }

    #[test]
    fn parses_read_property_ack_model_and_firmware() {
        let model = b"ExampleHVAC-500";
        let mut ack = vec![
            0x30,
            0x01,
            0x0c, // Complex-ACK, invoke 1, ReadProperty
            0x0c,
            0x02,
            0x00,
            0x00,
            0x64, // [0] device:100
            0x19,
            0x46, // [1] property 70 (Model Name)
            0x3e, // opening [3]
            0x75,
            (model.len() + 1) as u8,
            0x00, // CharString UTF-8
        ];
        ack.extend_from_slice(model);
        ack.push(0x3f); // closing [3]

        let pkt = wrap_bvlc(&ack);
        let obs = parse_bacnet_ip(&pkt).expect("ReadPropertyAck parses");
        assert_eq!(obs.service, "read_property_ack");
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(
            obs.model_hint,
            ModelState::Unique("ExampleHVAC-500".to_owned())
        );

        let fw = b"3.1.4";
        let mut fw_ack = vec![
            0x30,
            0x02,
            0x0c,
            0x0c,
            0x02,
            0x00,
            0x00,
            0x64,
            0x19,
            0x2c,
            0x3e,
            0x75,
            (fw.len() + 1) as u8,
            0x00,
        ];
        fw_ack.extend_from_slice(fw);
        fw_ack.push(0x3f);
        let obs = parse_bacnet_ip(&wrap_bvlc(&fw_ack)).expect("Firmware Ack parses");
        assert_eq!(obs.firmware_version.as_deref(), Some("3.1.4"));
    }

    #[test]
    fn parses_read_property_multiple_requests_and_segmented_acks() {
        let req = wrap_bvlc(&[0x00, 0x03, 0x08, 0x0e, 0x0c, 0x02, 0x00, 0x00, 0x64]);
        let obs = parse_bacnet_ip(&req).expect("RPM request parses");
        assert_eq!(obs.service, "read_property_multiple");
        assert_eq!(obs.role, OtRole::Client);

        let ack = wrap_bvlc(&[0x30, 0x01, 0x0e, 0x0c, 0x02, 0x00, 0x00, 0x64]);
        let obs = parse_bacnet_ip(&ack).expect("RPM ack parses");
        assert_eq!(obs.service, "read_property_multiple_ack");
        assert_eq!(obs.role, OtRole::Server);

        // Segmented Complex-ACK (0x38): seq + window occupy bytes 2..4, service choice at 4.
        let seg_ack = wrap_bvlc(&[0x38, 0x01, 0x00, 0x04, 0x0e, 0x0c, 0x02, 0x00, 0x00, 0x64]);
        let obs = parse_bacnet_ip(&seg_ack).expect("segmented RPM ack parses");
        assert_eq!(obs.service, "read_property_multiple_ack");
        assert_eq!(obs.role, OtRole::Server);
    }

    #[test]
    fn rejects_invalid_bvlc_and_port_only_noise() {
        assert!(parse_bacnet_ip(b"not bacnet bytes").is_none());
        assert!(parse_bacnet_ip(&[0x80, 0x0a, 0x00, 0x06, 0x01, 0x00]).is_none());
        assert!(parse_bacnet_ip(&[0x81, 0x0a, 0x00, 0x20, 0x01, 0x00]).is_none());
    }
}

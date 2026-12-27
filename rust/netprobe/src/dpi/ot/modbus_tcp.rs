//! Clean-room passive Modbus TCP dissector (`tcp/502`).
//!
//! Validates the 7-byte MBAP header (`protocol_id == 0`, `2 <= length <= 254`)
//! and standard function codes, plus FC 43 / MEI 14 Read Device Identification
//! responses (objects `0x00` VendorName, `0x01` ProductCode,
//! `0x02` MajorMinorRevision, `0x04` ProductName). VendorUrl (`0x03`) is
//! skipped to avoid emitting URLs by default.

use crate::classifier::ModelState;
use crate::dpi::ot::{OtRole, read_u16_be, sanitize_ascii_field};
use crate::dpi::text_headers::bounded_slice;

const MBAP_LEN: usize = 7;
const MAX_MODBUS_LENGTH: usize = 254;
const MAX_MEI_OBJECTS: usize = 16;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ModbusTcpObservation {
    pub function_code: u8,
    pub is_exception: bool,
    pub role: OtRole,
    pub vendor_name: Option<String>,
    pub product_code: Option<String>,
    pub firmware_version: Option<String>,
    pub model_hint: ModelState,
}

pub fn parse_modbus_tcp(
    payload: &[u8],
    source_port: u16,
    destination_port: u16,
) -> Option<ModbusTcpObservation> {
    let slice = bounded_slice(payload);
    if slice.len() < MBAP_LEN + 2 {
        return None;
    }

    let protocol_id = read_u16_be(slice, 2)?;
    let length = usize::from(read_u16_be(slice, 4)?);
    if protocol_id != 0 || !(2..=MAX_MODBUS_LENGTH).contains(&length) {
        return None;
    }
    let frame_end = 6usize.checked_add(length)?;
    if frame_end > slice.len() {
        return None;
    }

    let pdu = slice.get(MBAP_LEN..frame_end)?;
    let raw_fc = *pdu.first()?;
    let is_exception = raw_fc & 0x80 != 0;
    let base_fc = raw_fc & 0x7f;
    if !is_valid_function_code(base_fc) {
        return None;
    }

    if is_exception {
        let exc_code = *pdu.get(1)?;
        if pdu.len() != 2 || !(0x01..=0x0b).contains(&exc_code) {
            return None;
        }
    }

    let mut vendor_name = None;
    let mut product_code = None;
    let mut firmware_version = None;
    let mut model_hint = ModelState::Unseen;

    let is_mei_response = !is_exception
        && base_fc == 0x2b
        && pdu.get(1) == Some(&0x0e)
        && pdu.len() >= 7
        && parse_mei_device_id(
            pdu,
            &mut vendor_name,
            &mut product_code,
            &mut firmware_version,
            &mut model_hint,
        );

    let role = if is_exception || is_mei_response || (source_port == 502 && destination_port != 502)
    {
        OtRole::Server
    } else if destination_port == 502 && source_port != 502 {
        OtRole::Client
    } else {
        OtRole::Unknown
    };

    Some(ModbusTcpObservation {
        function_code: base_fc,
        is_exception,
        role,
        vendor_name,
        product_code,
        firmware_version,
        model_hint,
    })
}

fn is_valid_function_code(fc: u8) -> bool {
    matches!(
        fc,
        1..=8 | 11 | 12 | 15..=17 | 20..=24 | 43
    )
}

fn parse_mei_device_id(
    pdu: &[u8],
    vendor_name: &mut Option<String>,
    product_code: &mut Option<String>,
    firmware_version: &mut Option<String>,
    model_hint: &mut ModelState,
) -> bool {
    let read_dev_id_code = pdu[2];
    let conformity = pdu[3];
    let more_follows = pdu[4];
    let obj_count = usize::from(pdu[6]);

    if !(1..=4).contains(&read_dev_id_code)
        || !matches!(conformity, 0x01..=0x03 | 0x81..=0x83)
        || !matches!(more_follows, 0x00 | 0xFF)
    {
        return false;
    }

    let mut offset = 7usize;
    let mut parsed_any = false;
    for _ in 0..obj_count.min(MAX_MEI_OBJECTS) {
        let Some(&obj_id) = pdu.get(offset) else {
            break;
        };
        let Some(&obj_len) = pdu.get(offset.saturating_add(1)) else {
            break;
        };
        let Some(val_start) = offset.checked_add(2) else {
            break;
        };
        let Some(val_end) = val_start.checked_add(usize::from(obj_len)) else {
            break;
        };
        let Some(val_bytes) = pdu.get(val_start..val_end) else {
            break;
        };
        offset = val_end;
        parsed_any = true;

        let Some(value) = sanitize_ascii_field(val_bytes) else {
            continue;
        };
        match obj_id {
            0x00 => *vendor_name = Some(value),
            0x01 => *product_code = Some(value),
            0x02 => *firmware_version = Some(value),
            0x03 => {
                // Skip VendorUrl (0x03) by default to avoid emitting URLs.
            }
            0x04 => model_hint.add(&value),
            _ => {}
        }
    }

    parsed_any || obj_count == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_mei_response(objects: &[(u8, &[u8])]) -> Vec<u8> {
        let mut pdu = vec![0x2b, 0x0e, 0x01, 0x01, 0x00, 0x00, objects.len() as u8];
        for (id, value) in objects {
            pdu.push(*id);
            pdu.push(value.len() as u8);
            pdu.extend_from_slice(value);
        }
        let len = (1 + pdu.len()) as u16;
        let mut frame = vec![0x00, 0x01, 0x00, 0x00];
        frame.extend_from_slice(&len.to_be_bytes());
        frame.push(0x01); // unit id
        frame.extend_from_slice(&pdu);
        frame
    }

    #[test]
    fn parses_mei_read_device_id_and_skips_vendor_url() {
        let frame = build_mei_response(&[
            (0x00, b"AcmeAutomation"),
            (0x01, b"PLC-9000"),
            (0x02, b"4.2.1"),
            (0x03, b"https://secret.example.com/device"),
            (0x04, b"Model-X9"),
        ]);

        let obs = parse_modbus_tcp(&frame, 502, 51234).expect("MEI response parses");
        assert_eq!(obs.function_code, 43);
        assert!(!obs.is_exception);
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.vendor_name.as_deref(), Some("AcmeAutomation"));
        assert_eq!(obs.product_code.as_deref(), Some("PLC-9000"));
        assert_eq!(obs.firmware_version.as_deref(), Some("4.2.1"));
        assert_eq!(obs.model_hint, ModelState::Unique("Model-X9".to_owned()));
        assert!(!format!("{obs:?}").contains("secret.example.com"));

        for prefix_len in 0..frame.len() {
            let _ = parse_modbus_tcp(&frame[..prefix_len], 502, 51234);
        }
    }

    #[test]
    fn distinguishes_client_request_and_exception_response() {
        // Read Holding Registers request (FC 03)
        let req = [
            0x00, 0x02, 0x00, 0x00, 0x00, 0x06, 0x01, 0x03, 0x00, 0x00, 0x00, 0x0a,
        ];
        let obs = parse_modbus_tcp(&req, 51234, 502).expect("request parses");
        assert_eq!(obs.function_code, 3);
        assert_eq!(obs.role, OtRole::Client);

        // Exception response (0x83, illegal data address 0x02)
        let exc = [0x00, 0x02, 0x00, 0x00, 0x00, 0x03, 0x01, 0x83, 0x02];
        let obs = parse_modbus_tcp(&exc, 502, 51234).expect("exception parses");
        assert!(obs.is_exception);
        assert_eq!(obs.function_code, 3);
        assert_eq!(obs.role, OtRole::Server);
    }

    #[test]
    fn rejects_invalid_mbap_and_port_only_noise() {
        assert!(parse_modbus_tcp(b"not modbus traffic", 502, 51234).is_none());
        // Non-zero protocol_id
        assert!(
            parse_modbus_tcp(
                &[0x00, 0x01, 0x00, 0x01, 0x00, 0x06, 0x01, 0x03, 0, 0, 0, 1],
                502,
                51234
            )
            .is_none()
        );
        // Unknown function code 0x55
        assert!(
            parse_modbus_tcp(
                &[0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x01, 0x55],
                502,
                51234
            )
            .is_none()
        );
        // Length exceeds payload
        assert!(
            parse_modbus_tcp(
                &[0x00, 0x01, 0x00, 0x00, 0x00, 0x20, 0x01, 0x03],
                502,
                51234
            )
            .is_none()
        );
    }
}

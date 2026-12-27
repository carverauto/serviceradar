//! Clean-room passive EtherNet/IP & CIP dissector (`tcp/44818`, `udp/44818,2222`).
//!
//! Parses ODVA encapsulation headers (`0x0063` ListIdentity, `0x006F` SendRRData
//! with CIP `GetAttributeSingle` `0x0E`/`0x8E` on Identity Class `0x01`), and
//! validates UDP `2222` implicit I/O Common Packet Format frames.
//!
//! Device serial numbers are skipped before copying unless `capture_ot_serial`
//! is explicitly enabled (default `false`).

use crate::classifier::ModelState;
use crate::dpi::ot::{OtRole, read_u16_le, read_u32_le, sanitize_ascii_field};
use crate::dpi::text_headers::bounded_slice;

const EIP_HEADER_LEN: usize = 24;
const CMD_NOP: u16 = 0x0000;
const CMD_LIST_SERVICES: u16 = 0x0004;
const CMD_LIST_IDENTITY: u16 = 0x0063;
const CMD_LIST_INTERFACES: u16 = 0x0064;
const CMD_REGISTER_SESSION: u16 = 0x0065;
const CMD_UNREGISTER_SESSION: u16 = 0x0066;
const CMD_SEND_RR_DATA: u16 = 0x006f;
const CMD_SEND_UNIT_DATA: u16 = 0x0070;

const CPF_NULL_ADDRESS: u16 = 0x0000;
const CPF_LIST_IDENTITY_ITEM: u16 = 0x000c;
const CPF_CONNECTED_DATA: u16 = 0x00b1;
const CPF_UNCONNECTED_DATA: u16 = 0x00b2;
const CPF_SEQ_ADDRESS: u16 = 0x8002;
const MAX_CPF_ITEMS: usize = 8;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct EthernetIpObservation {
    pub command: u16,
    pub role: OtRole,
    pub vendor_id: Option<u16>,
    pub device_type: Option<u16>,
    pub device_type_name: Option<&'static str>,
    pub product_code: Option<u16>,
    pub firmware_version: Option<String>,
    pub model_hint: ModelState,
    pub serial_number: Option<u32>,
}

pub fn parse_ethernet_ip(payload: &[u8], capture_ot_serial: bool) -> Option<EthernetIpObservation> {
    let slice = bounded_slice(payload);
    if slice.len() < EIP_HEADER_LEN {
        return None;
    }

    let command = read_u16_le(slice, 0)?;
    if !matches!(
        command,
        CMD_NOP
            | CMD_LIST_SERVICES
            | CMD_LIST_IDENTITY
            | CMD_LIST_INTERFACES
            | CMD_REGISTER_SESSION
            | CMD_UNREGISTER_SESSION
            | CMD_SEND_RR_DATA
            | CMD_SEND_UNIT_DATA
    ) {
        return None;
    }

    let length = usize::from(read_u16_le(slice, 2)?);
    let status = read_u32_le(slice, 8)?;
    let frame_end = EIP_HEADER_LEN.checked_add(length)?;
    if frame_end > slice.len() || status > 0x0000_00ff {
        return None;
    }
    if command == CMD_NOP {
        return None;
    }

    let body = slice.get(EIP_HEADER_LEN..frame_end)?;
    let mut obs = EthernetIpObservation {
        command,
        role: OtRole::Unknown,
        vendor_id: None,
        device_type: None,
        device_type_name: None,
        product_code: None,
        firmware_version: None,
        model_hint: ModelState::Unseen,
        serial_number: None,
    };

    match command {
        CMD_LIST_IDENTITY => {
            if body.is_empty() {
                obs.role = OtRole::Client;
            } else {
                parse_list_identity_body(body, capture_ot_serial, &mut obs)?;
                obs.role = OtRole::Server;
            }
        }
        CMD_SEND_RR_DATA => {
            // 4-byte interface handle + 2-byte timeout + CPF
            if body.len() < 8 {
                return None;
            }
            parse_send_rr_cpf(&body[6..], &mut obs)?;
        }
        CMD_REGISTER_SESSION => {
            if body.len() != 4 || read_u16_le(body, 0)? != 1 {
                return None;
            }
            let session_handle = read_u32_le(slice, 4)?;
            obs.role = if session_handle == 0 {
                OtRole::Client
            } else {
                OtRole::Server
            };
        }
        _ => {}
    }

    Some(obs)
}

/// Validate UDP/2222 implicit I/O Common Packet Format framing.
pub fn parse_cip_implicit_io(payload: &[u8]) -> Option<EthernetIpObservation> {
    let slice = bounded_slice(payload);
    let item_count = usize::from(read_u16_le(slice, 0)?);
    if !(2..=MAX_CPF_ITEMS).contains(&item_count) {
        return None;
    }

    let mut offset = 2usize;
    let mut saw_seq_addr = false;
    let mut saw_conn_data = false;

    for _ in 0..item_count {
        let type_id = read_u16_le(slice, offset)?;
        let item_len = usize::from(read_u16_le(slice, offset.checked_add(2)?)?);
        let data_start = offset.checked_add(4)?;
        let data_end = data_start.checked_add(item_len)?;
        if data_end > slice.len() {
            return None;
        }
        match type_id {
            CPF_SEQ_ADDRESS if item_len == 8 => saw_seq_addr = true,
            CPF_CONNECTED_DATA if item_len >= 2 => saw_conn_data = true,
            _ => {}
        }
        offset = data_end;
    }

    if !(saw_seq_addr && saw_conn_data) {
        return None;
    }

    Some(EthernetIpObservation {
        command: CMD_SEND_UNIT_DATA,
        role: OtRole::Server,
        vendor_id: None,
        device_type: None,
        device_type_name: None,
        product_code: None,
        firmware_version: None,
        model_hint: ModelState::Unseen,
        serial_number: None,
    })
}

fn parse_list_identity_body(
    body: &[u8],
    capture_ot_serial: bool,
    obs: &mut EthernetIpObservation,
) -> Option<()> {
    let item_count = usize::from(read_u16_le(body, 0)?);
    if item_count == 0 || item_count > MAX_CPF_ITEMS {
        return None;
    }
    let mut offset = 2usize;
    for _ in 0..item_count {
        let type_id = read_u16_le(body, offset)?;
        let item_len = usize::from(read_u16_le(body, offset.checked_add(2)?)?);
        let data_start = offset.checked_add(4)?;
        let data_end = data_start.checked_add(item_len)?;
        let item = body.get(data_start..data_end)?;
        offset = data_end;

        if type_id != CPF_LIST_IDENTITY_ITEM {
            continue;
        }
        // 2 encap_ver + 16 sockaddr + 2 vendor + 2 devtype + 2 prodcode + 2 rev + 2 status + 4 serial + 1 name_len = 33
        if item.len() < 33 || read_u16_le(item, 0)? != 1 {
            return None;
        }
        let vendor_id = read_u16_le(item, 18)?;
        let device_type = read_u16_le(item, 20)?;
        let product_code = read_u16_le(item, 22)?;
        let rev_major = item[24];
        let rev_minor = item[25];
        let serial = read_u32_le(item, 28)?;
        let name_len = usize::from(item[32]);
        let name_end = 33usize.checked_add(name_len)?;
        let name_bytes = item.get(33..name_end)?;

        obs.vendor_id = Some(vendor_id);
        obs.device_type = Some(device_type);
        obs.device_type_name = Some(odva_device_type_name(device_type));
        obs.product_code = Some(product_code);
        obs.firmware_version = Some(format!("{rev_major}.{rev_minor}"));
        if capture_ot_serial {
            obs.serial_number = Some(serial);
        }
        if let Some(name) = sanitize_ascii_field(name_bytes) {
            obs.model_hint.add(&name);
        }
        return Some(());
    }
    None
}

fn parse_send_rr_cpf(cpf: &[u8], obs: &mut EthernetIpObservation) -> Option<()> {
    let item_count = usize::from(read_u16_le(cpf, 0)?);
    if item_count == 0 || item_count > MAX_CPF_ITEMS {
        return None;
    }
    let mut offset = 2usize;
    let mut valid_cpf = false;

    for _ in 0..item_count {
        let type_id = read_u16_le(cpf, offset)?;
        let item_len = usize::from(read_u16_le(cpf, offset.checked_add(2)?)?);
        let data_start = offset.checked_add(4)?;
        let data_end = data_start.checked_add(item_len)?;
        let item = cpf.get(data_start..data_end)?;
        offset = data_end;

        if type_id == CPF_NULL_ADDRESS && item_len == 0 {
            valid_cpf = true;
            continue;
        }
        if type_id == CPF_UNCONNECTED_DATA && !item.is_empty() {
            valid_cpf = true;
            let service = item[0];
            // CIP GetAttributeSingle request (0x0E) targeting Identity Class (0x01)
            if service == 0x0e && item.len() >= 4 {
                let path_words = usize::from(item[1]);
                let path_bytes = path_words.saturating_mul(2);
                if let Some(path) = item.get(2..2usize.checked_add(path_bytes)?)
                    && path.len() >= 2
                    && path[0] == 0x20
                    && path[1] == 0x01
                {
                    obs.role = OtRole::Client;
                }
            }
            // CIP GetAttributeSingle response (0x8E), reserved=0, general_status=0
            if service == 0x8e && item.len() >= 4 && item[1] == 0 && item[2] == 0 && item[3] == 0 {
                obs.role = OtRole::Server;
                // Attribute 7 (Product Name) short string: 1-byte len + text
                if let Some(&str_len) = item.get(4)
                    && str_len > 0
                    && item.len() == 5usize.saturating_add(usize::from(str_len))
                    && let Some(name) = sanitize_ascii_field(&item[5..])
                {
                    obs.model_hint.add(&name);
                }
            }
        }
    }

    valid_cpf.then_some(())
}

/// Open ODVA CIP Device Type code mapping.
pub const fn odva_device_type_name(device_type: u16) -> &'static str {
    match device_type {
        0x0002 => "vfd_drive",
        0x0007 => "io_adapter",
        0x000c => "io_adapter",
        0x000e => "plc",
        0x0018 => "hmi",
        _ => "plc",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_list_identity_response(
        vendor_id: u16,
        device_type: u16,
        serial: u32,
        product_name: &[u8],
    ) -> Vec<u8> {
        let mut item = Vec::new();
        item.extend_from_slice(&1u16.to_le_bytes()); // encap proto version
        item.extend_from_slice(&[0u8; 16]); // sockaddr
        item.extend_from_slice(&vendor_id.to_le_bytes());
        item.extend_from_slice(&device_type.to_le_bytes());
        item.extend_from_slice(&0x0042u16.to_le_bytes()); // product code
        item.push(21); // rev major
        item.push(11); // rev minor
        item.extend_from_slice(&0x0060u16.to_le_bytes()); // status
        item.extend_from_slice(&serial.to_le_bytes());
        item.push(product_name.len() as u8);
        item.extend_from_slice(product_name);
        item.push(0x00); // state

        let mut body = Vec::new();
        body.extend_from_slice(&1u16.to_le_bytes()); // item count
        body.extend_from_slice(&CPF_LIST_IDENTITY_ITEM.to_le_bytes());
        body.extend_from_slice(&(item.len() as u16).to_le_bytes());
        body.extend_from_slice(&item);

        let mut frame = Vec::new();
        frame.extend_from_slice(&CMD_LIST_IDENTITY.to_le_bytes());
        frame.extend_from_slice(&(body.len() as u16).to_le_bytes());
        frame.extend_from_slice(&0u32.to_le_bytes()); // session handle
        frame.extend_from_slice(&0u32.to_le_bytes()); // status
        frame.extend_from_slice(&[0u8; 8]); // sender context
        frame.extend_from_slice(&0u32.to_le_bytes()); // options
        frame.extend_from_slice(&body);
        frame
    }

    #[test]
    fn parses_list_identity_and_withholds_serial_by_default() {
        let frame = build_list_identity_response(0x0001, 0x000e, 0x1234_5678, b"ExamplePLC-1756");
        let obs = parse_ethernet_ip(&frame, false).expect("ListIdentity parses");
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.vendor_id, Some(1));
        assert_eq!(obs.device_type, Some(0x000e));
        assert_eq!(obs.device_type_name, Some("plc"));
        assert_eq!(obs.firmware_version.as_deref(), Some("21.11"));
        assert_eq!(
            obs.model_hint,
            ModelState::Unique("ExamplePLC-1756".to_owned())
        );
        assert_eq!(obs.serial_number, None);

        let opted_in = parse_ethernet_ip(&frame, true).expect("opted-in serial parses");
        assert_eq!(opted_in.serial_number, Some(0x1234_5678));

        for prefix_len in 0..frame.len() {
            let _ = parse_ethernet_ip(&frame[..prefix_len], false);
        }
    }

    #[test]
    fn parses_cip_get_attribute_single_and_implicit_io() {
        // SendRRData with CIP GetAttributeSingle response carrying Product Name
        let product = b"ExampleDrive-VFD";
        let mut cip = vec![0x8e, 0x00, 0x00, 0x00, product.len() as u8];
        cip.extend_from_slice(product);
        let mut body = vec![0, 0, 0, 0, 0, 0]; // interface handle + timeout
        body.extend_from_slice(&2u16.to_le_bytes()); // item count
        body.extend_from_slice(&CPF_NULL_ADDRESS.to_le_bytes());
        body.extend_from_slice(&0u16.to_le_bytes());
        body.extend_from_slice(&CPF_UNCONNECTED_DATA.to_le_bytes());
        body.extend_from_slice(&(cip.len() as u16).to_le_bytes());
        body.extend_from_slice(&cip);

        let mut frame = Vec::new();
        frame.extend_from_slice(&CMD_SEND_RR_DATA.to_le_bytes());
        frame.extend_from_slice(&(body.len() as u16).to_le_bytes());
        frame.extend_from_slice(&1u32.to_le_bytes());
        frame.extend_from_slice(&0u32.to_le_bytes());
        frame.extend_from_slice(&[0u8; 8]);
        frame.extend_from_slice(&0u32.to_le_bytes());
        frame.extend_from_slice(&body);

        let obs = parse_ethernet_ip(&frame, false).expect("SendRRData parses");
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(
            obs.model_hint,
            ModelState::Unique("ExampleDrive-VFD".to_owned())
        );

        let mut implicit = Vec::new();
        implicit.extend_from_slice(&2u16.to_le_bytes());
        implicit.extend_from_slice(&CPF_SEQ_ADDRESS.to_le_bytes());
        implicit.extend_from_slice(&8u16.to_le_bytes());
        implicit.extend_from_slice(&[0x01, 0x02, 0x03, 0x04, 0x00, 0x00, 0x00, 0x01]);
        implicit.extend_from_slice(&CPF_CONNECTED_DATA.to_le_bytes());
        implicit.extend_from_slice(&4u16.to_le_bytes());
        implicit.extend_from_slice(&[0x00, 0x01, 0xaa, 0x55]);
        assert!(parse_cip_implicit_io(&implicit).is_some());
    }

    #[test]
    fn rejects_arbitrary_bytes_on_enip_ports() {
        assert!(parse_ethernet_ip(b"not ethernet/ip bytes", false).is_none());
        assert!(parse_cip_implicit_io(b"not implicit cip").is_none());
        let bad_cmd = [0x99u8; 24];
        assert!(parse_ethernet_ip(&bad_cmd, false).is_none());
    }
}

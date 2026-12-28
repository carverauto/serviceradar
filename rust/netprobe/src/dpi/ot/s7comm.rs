//! Clean-room passive Siemens S7comm / S7comm+ dissector (`tcp/102`).
//!
//! Validates RFC 1006 TPKT (`0x03 0x00`), ISO 8073 COTP (`0xF0` DT Data), and
//! S7comm (`0x32`) / S7comm+ (`0x72`) headers. Parses SZL `0x0011` (Module
//! Identification) and `0x001C` (Component Identification) Userdata responses
//! to extract PLC family, order code, and firmware version.

use crate::classifier::ModelState;
use crate::dpi::ot::{OtRole, read_u16_be, sanitize_ascii_field};
use crate::dpi::text_headers::bounded_slice;

const TPKT_LEN: usize = 4;
const S7_PROTO_ID: u8 = 0x32;
const S7_PLUS_PROTO_ID: u8 = 0x72;
const MAX_SZL_RECORDS: usize = 16;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct S7CommObservation {
    pub is_s7_plus: bool,
    pub role: OtRole,
    pub szl_id: Option<u16>,
    pub family: Option<&'static str>,
    pub model_hint: ModelState,
    pub firmware_version: Option<String>,
}

pub fn parse_s7comm(payload: &[u8]) -> Option<S7CommObservation> {
    let slice = bounded_slice(payload);
    if slice.len() < TPKT_LEN + 3 {
        return None;
    }

    // RFC 1006 TPKT header
    if slice[0] != 0x03 || slice[1] != 0x00 {
        return None;
    }
    let tpkt_len = usize::from(read_u16_be(slice, 2)?);
    if tpkt_len < TPKT_LEN + 3 || tpkt_len > slice.len() {
        return None;
    }

    // ISO 8073 COTP header
    let cotp_li = usize::from(slice[TPKT_LEN]);
    let cotp_end = TPKT_LEN.checked_add(1)?.checked_add(cotp_li)?;
    if cotp_li < 2 || cotp_end > tpkt_len {
        return None;
    }
    let pdu_type = slice[TPKT_LEN + 1] & 0xf0;
    if pdu_type != 0xf0 {
        return None;
    }

    let s7 = slice.get(cotp_end..tpkt_len)?;
    let proto_id = *s7.first()?;

    if proto_id == S7_PLUS_PROTO_ID {
        return parse_s7_plus(s7);
    }
    if proto_id != S7_PROTO_ID || s7.len() < 10 {
        return None;
    }

    let rosctr = s7[1];
    if !matches!(rosctr, 0x01 | 0x02 | 0x03 | 0x07) {
        return None;
    }
    let reserved = read_u16_be(s7, 2)?;
    if reserved != 0x0000 {
        return None;
    }
    let param_len = usize::from(read_u16_be(s7, 6)?);
    let data_len = usize::from(read_u16_be(s7, 8)?);
    let header_len: usize = if matches!(rosctr, 0x02 | 0x03) {
        12
    } else {
        10
    };
    let param_end = header_len.checked_add(param_len)?;
    let data_end = param_end.checked_add(data_len)?;
    if data_end > s7.len() {
        return None;
    }

    let mut obs = S7CommObservation {
        is_s7_plus: false,
        role: match rosctr {
            0x01 => OtRole::Client,
            0x02 | 0x03 => OtRole::Server,
            _ => OtRole::Unknown,
        },
        szl_id: None,
        family: None,
        model_hint: ModelState::Unseen,
        firmware_version: None,
    };

    if rosctr == 0x07 {
        let params = s7.get(header_len..param_end)?;
        let data = s7.get(param_end..data_end)?;
        parse_userdata_szl(params, data, &mut obs);
    }

    Some(obs)
}

fn parse_s7_plus(s7: &[u8]) -> Option<S7CommObservation> {
    if s7.len() < 6 {
        return None;
    }
    let version = s7[1];
    if !(1..=3).contains(&version) {
        return None;
    }
    let data_len = usize::from(read_u16_be(s7, 2)?);
    let end = 4usize.checked_add(data_len)?;
    if end > s7.len() {
        return None;
    }
    Some(S7CommObservation {
        is_s7_plus: true,
        role: OtRole::Server,
        szl_id: None,
        family: Some("S7-1200/1500"),
        model_hint: ModelState::Unseen,
        firmware_version: None,
    })
}

fn parse_userdata_szl(params: &[u8], data: &[u8], obs: &mut S7CommObservation) {
    // Parameter header for Userdata: [0x00, 0x01, 0x12, param_tail_len, method, type_group, subfunc, seq]
    if params.len() < 8 || params[0..3] != [0x00, 0x01, 0x12] {
        return;
    }
    let type_group = params[5];
    let msg_type = type_group >> 4;
    let group = type_group & 0x0f;
    let subfunc = params[6];
    // group 0x04 = CPU functions, subfunc 0x01 = Read SZL
    if group != 0x04 || subfunc != 0x01 {
        return;
    }
    if msg_type == 0x04 {
        obs.role = OtRole::Client;
        return;
    }
    if msg_type != 0x08 {
        return;
    }
    obs.role = OtRole::Server;

    // Data header: return_code (0xFF), transport_size (0x09), data_len (u16), szl_id (u16), szl_index (u16), len_dr (u16), n_dr (u16)
    if data.len() < 12 || data[0] != 0xff || data[1] != 0x09 {
        return;
    }
    let Some(szl_id) = read_u16_be(data, 4) else {
        return;
    };
    let szl_base = szl_id & 0x00ff;
    if !matches!(szl_base, 0x11 | 0x1c) {
        return;
    }
    obs.szl_id = Some(szl_id);
    let (Some(len_dr), Some(n_dr)) = (read_u16_be(data, 8), read_u16_be(data, 10)) else {
        return;
    };
    let len_dr = usize::from(len_dr);
    if len_dr < 4 {
        return;
    }

    let mut offset = 12usize;
    for _ in 0..usize::from(n_dr).min(MAX_SZL_RECORDS) {
        let Some(end) = offset.checked_add(len_dr) else {
            break;
        };
        let Some(rec) = data.get(offset..end) else {
            break;
        };
        offset = end;

        let Some(index) = read_u16_be(rec, 0) else {
            continue;
        };
        if szl_base == 0x11 {
            // Order code (up to 20 bytes starting at offset 2), then version at tail.
            // Preserve a family already identified by an earlier record (e.g. 0x0001)
            // so later auxiliary records (e.g. 0x0081) do not overwrite it with None.
            let code_end = rec.len().min(22);
            if let Some(code) = sanitize_ascii_field(&rec[2..code_end]) {
                obs.family = obs.family.or_else(|| infer_s7_family(&code));
                if index == 0x0001 {
                    obs.model_hint.add(&code);
                }
            }
            if index == 0x0007 && rec.len() >= 28 {
                obs.firmware_version = Some(format!("V{}.{}.{}", rec[25], rec[26], rec[27]));
            }
        } else if szl_base == 0x1c
            && index == 0x0002
            && let Some(text) = sanitize_ascii_field(&rec[2..])
        {
            obs.family = obs.family.or_else(|| infer_s7_family(&text));
            obs.model_hint.add(&text);
        }
    }
}

fn infer_s7_family(text: &str) -> Option<&'static str> {
    let upper = text.to_ascii_uppercase();
    if upper.contains("300") || upper.contains("6ES7 3") {
        Some("S7-300")
    } else if upper.contains("400") || upper.contains("6ES7 4") {
        Some("S7-400")
    } else if upper.contains("1200") || upper.contains("6ES7 2") {
        Some("S7-1200")
    } else if upper.contains("1500") || upper.contains("6ES7 5") {
        Some("S7-1500")
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wrap_tpkt_cotp(s7: &[u8]) -> Vec<u8> {
        let total = (4 + 3 + s7.len()) as u16;
        let mut out = vec![0x03, 0x00];
        out.extend_from_slice(&total.to_be_bytes());
        out.extend_from_slice(&[0x02, 0xf0, 0x80]); // COTP DT Data
        out.extend_from_slice(s7);
        out
    }

    #[test]
    fn parses_szl_0011_module_id_and_firmware() {
        let params = [
            0x00, 0x01, 0x12, 0x08, 0x12, 0x84, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
        ];
        let mut rec = vec![0x00, 0x07]; // index 0x0007 (firmware)
        let mut code = b"EX-1500-ORDER-0001".to_vec();
        code.resize(20, b' ');
        rec.extend_from_slice(&code);
        rec.extend_from_slice(&[0x00, 0x00, 0x00, 0x02, 0x09, 0x04]); // fw V2.9.4

        let mut data = vec![0xff, 0x09];
        data.extend_from_slice(&((8 + rec.len()) as u16).to_be_bytes());
        data.extend_from_slice(&0x0011u16.to_be_bytes());
        data.extend_from_slice(&0x0000u16.to_be_bytes());
        data.extend_from_slice(&(rec.len() as u16).to_be_bytes());
        data.extend_from_slice(&1u16.to_be_bytes());
        data.extend_from_slice(&rec);

        let mut s7 = vec![0x32, 0x07, 0x00, 0x00, 0x00, 0x01];
        s7.extend_from_slice(&(params.len() as u16).to_be_bytes());
        s7.extend_from_slice(&(data.len() as u16).to_be_bytes());
        s7.extend_from_slice(&params);
        s7.extend_from_slice(&data);

        let pkt = wrap_tpkt_cotp(&s7);
        let obs = parse_s7comm(&pkt).expect("SZL 0x0011 parses");
        assert!(!obs.is_s7_plus);
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.szl_id, Some(0x0011));
        assert_eq!(obs.family, Some("S7-1500"));
        assert_eq!(obs.firmware_version.as_deref(), Some("V2.9.4"));

        for prefix_len in 0..pkt.len() {
            let _ = parse_s7comm(&pkt[..prefix_len]);
        }
    }

    #[test]
    fn parses_multi_record_szl_0011_without_clobbering_family_and_accepts_partial_lists() {
        let build_szl = |szl_id: u16, records: &[Vec<u8>]| -> Vec<u8> {
            let params = [
                0x00, 0x01, 0x12, 0x08, 0x12, 0x84, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
            ];
            let rec_len = records[0].len();
            let mut data = vec![0xff, 0x09];
            data.extend_from_slice(&((8 + rec_len * records.len()) as u16).to_be_bytes());
            data.extend_from_slice(&szl_id.to_be_bytes());
            data.extend_from_slice(&0x0000u16.to_be_bytes());
            data.extend_from_slice(&(rec_len as u16).to_be_bytes());
            data.extend_from_slice(&(records.len() as u16).to_be_bytes());
            for rec in records {
                data.extend_from_slice(rec);
            }
            let mut s7 = vec![0x32, 0x07, 0x00, 0x00, 0x00, 0x01];
            s7.extend_from_slice(&(params.len() as u16).to_be_bytes());
            s7.extend_from_slice(&(data.len() as u16).to_be_bytes());
            s7.extend_from_slice(&params);
            s7.extend_from_slice(&data);
            wrap_tpkt_cotp(&s7)
        };

        let make_rec = |index: u16, text: &[u8], tail: [u8; 6]| -> Vec<u8> {
            let mut rec = index.to_be_bytes().to_vec();
            let mut code = text.to_vec();
            code.resize(20, 0);
            rec.extend_from_slice(&code);
            rec.extend_from_slice(&tail);
            rec
        };

        // Multi-record 0x0011: rec[0] identifies family, rec[1] carries firmware,
        // rec[2] (0x0081) carries an auxiliary string that must NOT erase family.
        let recs = vec![
            make_rec(
                0x0001,
                b"EX-300-CPU-0001",
                [0x00, 0x00, 0x00, 0x01, 0x00, 0x00],
            ),
            make_rec(0x0007, b"", [0x00, 0x00, b'V', 0x03, 0x02, 0x06]),
            make_rec(0x0081, b"BOOTLOADER", [0x00; 6]),
        ];
        let obs = parse_s7comm(&build_szl(0x0011, &recs)).expect("multi-record 0x0011 parses");
        assert_eq!(obs.szl_id, Some(0x0011));
        assert_eq!(obs.family, Some("S7-300"));
        assert_eq!(
            obs.model_hint,
            ModelState::Unique("EX-300-CPU-0001".to_owned())
        );
        assert_eq!(obs.firmware_version.as_deref(), Some("V3.2.6"));

        // Single-record partial list 0x0111 and 0x011C must be decoded just like 0x0011/0x001C.
        let partial_11 = build_szl(0x0111, &[make_rec(0x0001, b"EX-1200-CPU-0002", [0x00; 6])]);
        let obs11 = parse_s7comm(&partial_11).expect("partial 0x0111 parses");
        assert_eq!(obs11.szl_id, Some(0x0111));
        assert_eq!(obs11.family, Some("S7-1200"));

        let partial_1c = build_szl(0x011c, &[make_rec(0x0002, b"EX-400-STATION", [0x00; 6])]);
        let obs1c = parse_s7comm(&partial_1c).expect("partial 0x011c parses");
        assert_eq!(obs1c.szl_id, Some(0x011c));
        assert_eq!(obs1c.family, Some("S7-400"));
    }

    #[test]
    fn parses_s7_plus_and_rejects_noise() {
        let s7p = wrap_tpkt_cotp(&[0x72, 0x01, 0x00, 0x02, 0x00, 0x00]);
        let obs = parse_s7comm(&s7p).expect("S7comm+ parses");
        assert!(obs.is_s7_plus);
        assert_eq!(obs.role, OtRole::Server);
        assert_eq!(obs.family, Some("S7-1200/1500"));

        assert!(parse_s7comm(b"not s7comm bytes").is_none());
        assert!(
            parse_s7comm(&[0x03, 0x01, 0x00, 0x0a, 0x02, 0xf0, 0x80, 0x32, 0x01, 0x00]).is_none()
        );
    }
}

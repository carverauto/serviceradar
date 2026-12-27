//! Bounded passive NetBIOS Name Service dissector (`udp/137`, RFC 1002).
//!
//! Extracts service suffix role hints (`<00>`, `<1b>`, `<1c>`, `<1d>`, `<20>`)
//! while keeping decoded hostnames internal and redacted from `Debug`.

use std::fmt;

use crate::dpi::text_headers::bounded_slice;

const NBNS_HEADER_LEN: usize = 12;
const NBNS_ENCODED_NAME_LEN: usize = 32;
const MAX_RECORDS: usize = 16;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub enum NbnsRole {
    Workstation,
    Messenger,
    DomainMasterBrowser,
    DomainController,
    LocalMasterBrowser,
    FileServer,
}

impl NbnsRole {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Workstation => "workstation",
            Self::Messenger => "messenger",
            Self::DomainMasterBrowser => "domain_master_browser",
            Self::DomainController => "domain_controller",
            Self::LocalMasterBrowser => "local_master_browser",
            Self::FileServer => "file_server",
        }
    }

    fn from_suffix(suffix: u8) -> Option<Self> {
        match suffix {
            0x00 => Some(Self::Workstation),
            0x03 => Some(Self::Messenger),
            0x1b => Some(Self::DomainMasterBrowser),
            0x1c => Some(Self::DomainController),
            0x1d => Some(Self::LocalMasterBrowser),
            0x20 => Some(Self::FileServer),
            _ => None,
        }
    }
}

#[derive(Clone, Eq, PartialEq)]
pub struct NbnsObservation {
    pub is_response: bool,
    pub opcode: u8,
    pub roles: Vec<NbnsRole>,
    name: Option<String>,
}

impl NbnsObservation {
    #[allow(dead_code)]
    pub fn internal_name(&self) -> Option<&str> {
        self.name.as_deref()
    }
}

impl fmt::Debug for NbnsObservation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NbnsObservation")
            .field("is_response", &self.is_response)
            .field("opcode", &self.opcode)
            .field("roles", &self.roles)
            .field("name", &self.name.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

pub fn parse_nbns(payload: &[u8]) -> Option<NbnsObservation> {
    let payload = bounded_slice(payload);
    if payload.len() < NBNS_HEADER_LEN {
        return None;
    }

    let flags = u16::from_be_bytes([payload[2], payload[3]]);
    let is_response = flags & 0x8000 != 0;
    let opcode = ((flags >> 11) & 0x0f) as u8;
    if !matches!(opcode, 0 | 5 | 6 | 7 | 8) {
        return None;
    }
    let qdcount = usize::from(u16::from_be_bytes([payload[4], payload[5]]));
    let ancount = usize::from(u16::from_be_bytes([payload[6], payload[7]]));
    let nscount = usize::from(u16::from_be_bytes([payload[8], payload[9]]));
    let arcount = usize::from(u16::from_be_bytes([payload[10], payload[11]]));
    if qdcount == 0 && ancount == 0 && nscount == 0 && arcount == 0 {
        return None;
    }

    let mut offset = NBNS_HEADER_LEN;
    let mut roles = Vec::new();
    let mut name = None;
    let mut parsed_any_name = false;

    for _ in 0..qdcount.min(MAX_RECORDS) {
        let Some((decoded, suffix, next)) = read_nbns_name(payload, offset) else {
            return None;
        };
        parsed_any_name = true;
        if name.is_none() {
            name = Some(decoded);
        }
        push_role(&mut roles, suffix);
        offset = next.checked_add(4)?;
        if offset > payload.len() {
            return None;
        }
    }

    let rr_total = ancount
        .saturating_add(nscount)
        .saturating_add(arcount)
        .min(MAX_RECORDS);
    for _ in 0..rr_total {
        let Some((decoded, suffix, next)) = read_nbns_name(payload, offset) else {
            break;
        };
        parsed_any_name = true;
        if name.is_none() {
            name = Some(decoded);
        }
        push_role(&mut roles, suffix);
        let Some(rr_hdr) = payload.get(next..next.checked_add(10)?) else {
            break;
        };
        let rr_type = u16::from_be_bytes([rr_hdr[0], rr_hdr[1]]);
        let rdlen = usize::from(u16::from_be_bytes([rr_hdr[8], rr_hdr[9]]));
        let rdata_start = next.checked_add(10)?;
        let rdata_end = rdata_start.checked_add(rdlen)?;
        let Some(rdata) = payload.get(rdata_start..rdata_end) else {
            break;
        };
        // Node status response (NBSTAT, type 0x0021) lists 18-byte name entries.
        if rr_type == 0x0021 && !rdata.is_empty() {
            let count = usize::from(rdata[0]).min(MAX_RECORDS);
            let mut pos = 1usize;
            for _ in 0..count {
                let Some(entry) = rdata.get(pos..pos.checked_add(18)?) else {
                    break;
                };
                push_role(&mut roles, entry[15]);
                pos += 18;
            }
        }
        offset = rdata_end;
    }

    if !parsed_any_name {
        return None;
    }
    roles.sort();

    Some(NbnsObservation {
        is_response,
        opcode,
        roles,
        name,
    })
}

fn push_role(roles: &mut Vec<NbnsRole>, suffix: u8) {
    if let Some(role) = NbnsRole::from_suffix(suffix)
        && !roles.contains(&role)
    {
        roles.push(role);
    }
}

fn read_nbns_name(payload: &[u8], start: usize) -> Option<(String, u8, usize)> {
    let mut current = start;
    let mut return_next: Option<usize> = None;
    for _ in 0..8 {
        let first = *payload.get(current)?;
        if first & 0xc0 == 0xc0 {
            let second = *payload.get(current.checked_add(1)?)?;
            let target = usize::from(u16::from_be_bytes([first & 0x3f, second]));
            if target >= current {
                return None;
            }
            if return_next.is_none() {
                return_next = Some(current + 2);
            }
            current = target;
            continue;
        }
        break;
    }
    let first = *payload.get(current)?;
    if first & 0xc0 == 0xc0 {
        return None;
    }
    let res = read_nbns_name_at(payload, current)?;
    Some((res.0, res.1, return_next.unwrap_or(res.2)))
}

fn read_nbns_name_at(payload: &[u8], start: usize) -> Option<(String, u8, usize)> {
    let first = *payload.get(start)?;
    if usize::from(first) != NBNS_ENCODED_NAME_LEN {
        return None;
    }
    let encoded_start = start.checked_add(1)?;
    let encoded_end = encoded_start.checked_add(NBNS_ENCODED_NAME_LEN)?;
    let encoded = payload.get(encoded_start..encoded_end)?;
    let mut decoded_bytes = [0u8; 16];
    for (idx, chunk) in encoded.as_chunks::<2>().0.iter().enumerate() {
        let hi = chunk[0].checked_sub(b'A')?;
        let lo = chunk[1].checked_sub(b'A')?;
        if hi > 15 || lo > 15 {
            return None;
        }
        decoded_bytes[idx] = (hi << 4) | lo;
    }
    let suffix = decoded_bytes[15];
    let text = String::from_utf8_lossy(&decoded_bytes[..15])
        .trim()
        .to_owned();
    let mut next = encoded_end;
    while next < payload.len() {
        let len = payload[next];
        if len == 0 {
            return Some((text, suffix, next + 1));
        }
        if len & 0xc0 == 0xc0 {
            if next + 2 > payload.len() {
                return None;
            }
            return Some((text, suffix, next + 2));
        }
        if len > 63 {
            return None;
        }
        next = next.checked_add(1 + usize::from(len))?;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::{NbnsRole, parse_nbns};

    fn encode_nbns_name(name: &str, suffix: u8) -> Vec<u8> {
        let mut raw = [b' '; 16];
        let bytes = name.as_bytes();
        let copy_len = bytes.len().min(15);
        raw[..copy_len].copy_from_slice(&bytes[..copy_len]);
        raw[15] = suffix;
        let mut out = vec![32u8];
        for b in raw {
            out.push(b'A' + (b >> 4));
            out.push(b'A' + (b & 0x0f));
        }
        out.push(0);
        out
    }

    #[test]
    fn parses_nbns_registration_role_and_redacts_name_in_debug() {
        let mut pkt = vec![0x12, 0x34, 0x29, 0x10, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        pkt.extend_from_slice(&encode_nbns_name("FILESRV01", 0x20));
        pkt.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);

        let obs = parse_nbns(&pkt).expect("valid NBNS registration parses");
        assert_eq!(obs.opcode, 5);
        assert_eq!(obs.roles, vec![NbnsRole::FileServer]);
        assert_eq!(obs.internal_name(), Some("FILESRV01"));
        assert!(!format!("{obs:?}").contains("FILESRV01"));

        for prefix_len in 0..pkt.len() {
            let _ = parse_nbns(&pkt[..prefix_len]);
        }
    }

    #[test]
    fn rejects_malformed_or_non_nbns_bytes() {
        let mut bad = vec![0x12, 0x34, 0x00, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        bad.push(32);
        bad.extend_from_slice(&[b'Z'; 32]);
        bad.push(0);
        bad.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);
        assert!(parse_nbns(&bad).is_none());
        assert!(parse_nbns(b"not-nbns").is_none());
    }
}

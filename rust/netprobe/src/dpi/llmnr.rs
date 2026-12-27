//! Bounded passive LLMNR dissector (`udp/5355`, RFC 4795).
//!
//! Reuses `crate::mdns::read_dns_name` for strictly-backward compression bounds
//! and never emits queried hostnames.

use crate::dpi::text_headers::bounded_slice;
use crate::mdns::read_dns_name;

const LLMNR_HEADER_LEN: usize = 12;
const MAX_RR_TYPES: usize = 16;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LlmnrObservation {
    pub is_response: bool,
    pub rr_types: Vec<u16>,
}

pub fn parse_llmnr(payload: &[u8]) -> Option<LlmnrObservation> {
    let payload = bounded_slice(payload);
    if payload.len() < LLMNR_HEADER_LEN {
        return None;
    }

    let flags = u16::from_be_bytes([payload[2], payload[3]]);
    let is_response = flags & 0x8000 != 0;
    let opcode = (flags >> 11) & 0x0f;
    // RFC 4795 requires OPCODE == 0 and reserves bits 4..11 for C/TC/T/Z.
    if opcode != 0 {
        return None;
    }
    let qdcount = usize::from(u16::from_be_bytes([payload[4], payload[5]]));
    let ancount = usize::from(u16::from_be_bytes([payload[6], payload[7]]));
    if qdcount == 0 && ancount == 0 {
        return None;
    }

    let mut offset = LLMNR_HEADER_LEN;
    let mut rr_types = Vec::new();

    for _ in 0..qdcount.min(MAX_RR_TYPES) {
        let (_, next) = read_dns_name(payload, offset)?;
        let qhdr = payload.get(next..next.checked_add(4)?)?;
        let qtype = u16::from_be_bytes([qhdr[0], qhdr[1]]);
        push_rr_type(&mut rr_types, qtype);
        offset = next + 4;
    }

    for _ in 0..ancount.min(MAX_RR_TYPES) {
        let Some((_, next)) = read_dns_name(payload, offset) else {
            break;
        };
        let Some(hdr) = payload.get(next..next.checked_add(10)?) else {
            break;
        };
        let rr_type = u16::from_be_bytes([hdr[0], hdr[1]]);
        let rdlen = usize::from(u16::from_be_bytes([hdr[8], hdr[9]]));
        let rdata_end = next.checked_add(10)?.checked_add(rdlen)?;
        if rdata_end > payload.len() {
            break;
        }
        push_rr_type(&mut rr_types, rr_type);
        offset = rdata_end;
    }

    if rr_types.is_empty() {
        return None;
    }
    rr_types.sort();

    Some(LlmnrObservation {
        is_response,
        rr_types,
    })
}

fn push_rr_type(types: &mut Vec<u16>, rr_type: u16) {
    if types.len() < MAX_RR_TYPES && !types.contains(&rr_type) {
        types.push(rr_type);
    }
}

#[cfg(test)]
mod tests {
    use super::parse_llmnr;

    #[test]
    fn parses_llmnr_query_and_withholds_qname() {
        let mut pkt = vec![0xaa, 0xbb, 0x00, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        pkt.push(11);
        pkt.extend_from_slice(b"secret-host");
        pkt.push(0);
        pkt.extend_from_slice(&[0x00, 0x01, 0x00, 0x01]);

        let obs = parse_llmnr(&pkt).expect("valid LLMNR query parses");
        assert!(!obs.is_response);
        assert_eq!(obs.rr_types, vec![1]);
        assert!(!format!("{obs:?}").contains("secret-host"));

        for prefix_len in 0..pkt.len() {
            let _ = parse_llmnr(&pkt[..prefix_len]);
        }
    }

    #[test]
    fn rejects_invalid_opcode_and_self_pointer_loop() {
        let bad_opcode = [0x00, 0x01, 0x08, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        assert!(parse_llmnr(&bad_opcode).is_none());

        let loop_pkt = [
            0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0xc0, 0x0c, 0x00, 0x01, 0x00,
            0x01,
        ];
        assert!(parse_llmnr(&loop_pkt).is_none());
    }
}

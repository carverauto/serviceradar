//! Bounded passive NetBIOS Name Service dissector (`udp/137`, RFC 1002).
//!
//! Extracts service suffix role hints (`<00>`, `<1b>`, `<1c>`, `<1d>`, `<20>`)
//! only from evidence the sender owns: name registration/refresh requests,
//! node-status responses, and positive query answers whose NB address is the
//! sender's own. Decoded names are never retained.

use std::net::IpAddr;

use crate::dpi::text_headers::bounded_slice;

const NBNS_HEADER_LEN: usize = 12;
const NBNS_ENCODED_NAME_LEN: usize = 32;
const MAX_RECORDS: usize = 16;
const RR_TYPE_NB: u16 = 0x0020;
const RR_TYPE_NBSTAT: u16 = 0x0021;
const RR_CLASS_IN: u16 = 0x0001;
const NB_ENTRY_LEN: usize = 6;
const NODE_STATUS_ENTRY_LEN: usize = 18;
const NAME_FLAG_GROUP: u16 = 0x8000;
const NAME_FLAG_DEREGISTERING: u16 = 0x1000;
const NAME_FLAG_CONFLICT: u16 = 0x0800;
const NAME_FLAG_ACTIVE: u16 = 0x0400;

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

    fn from_suffix(suffix: u8, is_group: bool) -> Option<Self> {
        match (suffix, is_group) {
            (0x00, false) => Some(Self::Workstation),
            (0x03, false) => Some(Self::Messenger),
            (0x1b, false) => Some(Self::DomainMasterBrowser),
            (0x1c, true) => Some(Self::DomainController),
            (0x1d, false) => Some(Self::LocalMasterBrowser),
            (0x20, false) => Some(Self::FileServer),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NbnsObservation {
    pub is_response: bool,
    pub opcode: u8,
    pub roles: Vec<NbnsRole>,
}

pub fn parse_nbns(payload: &[u8], sender: IpAddr) -> Option<NbnsObservation> {
    let payload = bounded_slice(payload);
    if payload.len() < NBNS_HEADER_LEN {
        return None;
    }

    let flags = u16::from_be_bytes([payload[2], payload[3]]);
    let is_response = flags & 0x8000 != 0;
    let opcode = ((flags >> 11) & 0x0f) as u8;
    let rcode = flags & 0x000f;
    if rcode != 0 {
        return None;
    }
    let registration = !is_response && matches!(opcode, 5 | 8);
    let query_response = is_response && opcode == 0;
    if !registration && !query_response {
        return None;
    }
    let qdcount = usize::from(u16::from_be_bytes([payload[4], payload[5]]));
    let ancount = usize::from(u16::from_be_bytes([payload[6], payload[7]]));
    let nscount = usize::from(u16::from_be_bytes([payload[8], payload[9]]));
    let arcount = usize::from(u16::from_be_bytes([payload[10], payload[11]]));
    let sender_v4 = match sender {
        IpAddr::V4(v4) => Some(v4.octets()),
        IpAddr::V6(_) => None,
    };

    let mut offset = NBNS_HEADER_LEN;
    let mut roles = Vec::new();

    if registration {
        if qdcount != 1 || ancount != 0 || nscount != 0 || arcount == 0 {
            return None;
        }
        let (qname, next) = read_nbns_name(payload, offset)?;
        let qhdr = payload.get(next..next.checked_add(4)?)?;
        if u16::from_be_bytes([qhdr[0], qhdr[1]]) != RR_TYPE_NB
            || u16::from_be_bytes([qhdr[2], qhdr[3]]) != RR_CLASS_IN
        {
            return None;
        }
        let record = read_record(payload, next.checked_add(4)?)?;
        if record.name == qname
            && record.rr_type == RR_TYPE_NB
            && record.rr_class == RR_CLASS_IN
            && let Some(is_group) = nb_owner_group(record.rdata, sender_v4)
        {
            push_role(&mut roles, suffix_of(qname), is_group);
        }
    } else {
        for _ in 0..qdcount.min(MAX_RECORDS) {
            let (_, next) = read_nbns_name(payload, offset)?;
            offset = next.checked_add(4)?;
            if offset > payload.len() {
                return None;
            }
        }
        for _ in 0..ancount.min(MAX_RECORDS) {
            let record = read_record(payload, offset)?;
            match (record.rr_type, record.rr_class) {
                (RR_TYPE_NB, RR_CLASS_IN) => {
                    if let Some(is_group) = nb_owner_group(record.rdata, sender_v4) {
                        push_role(&mut roles, suffix_of(record.name), is_group);
                    }
                }
                (RR_TYPE_NBSTAT, RR_CLASS_IN) => {
                    let count = usize::from(*record.rdata.first()?).min(MAX_RECORDS);
                    for idx in 0..count {
                        let start = 1 + idx * NODE_STATUS_ENTRY_LEN;
                        let entry = record.rdata.get(start..start + NODE_STATUS_ENTRY_LEN)?;
                        let flags = u16::from_be_bytes([entry[16], entry[17]]);
                        if flags & NAME_FLAG_ACTIVE != 0
                            && flags & (NAME_FLAG_DEREGISTERING | NAME_FLAG_CONFLICT) == 0
                        {
                            push_role(&mut roles, entry[15], flags & NAME_FLAG_GROUP != 0);
                        }
                    }
                }
                _ => {}
            }
            offset = record.end;
        }
    }

    if roles.is_empty() {
        return None;
    }
    roles.sort();

    Some(NbnsObservation {
        is_response,
        opcode,
        roles,
    })
}

struct ResourceRecord<'a> {
    name: &'a [u8],
    rr_type: u16,
    rr_class: u16,
    rdata: &'a [u8],
    end: usize,
}

fn read_record(payload: &[u8], offset: usize) -> Option<ResourceRecord<'_>> {
    let (name, next) = read_nbns_name(payload, offset)?;
    let rr_hdr = payload.get(next..next.checked_add(10)?)?;
    let rdlen = usize::from(u16::from_be_bytes([rr_hdr[8], rr_hdr[9]]));
    let rdata_start = next.checked_add(10)?;
    let end = rdata_start.checked_add(rdlen)?;
    Some(ResourceRecord {
        name,
        rr_type: u16::from_be_bytes([rr_hdr[0], rr_hdr[1]]),
        rr_class: u16::from_be_bytes([rr_hdr[2], rr_hdr[3]]),
        rdata: payload.get(rdata_start..end)?,
        end,
    })
}

/// The group flag of the entry naming `sender` when the NB RDATA holds whole
/// 6-byte entries and one of them names `sender`.
fn nb_owner_group(rdata: &[u8], sender_v4: Option<[u8; 4]>) -> Option<bool> {
    let ip = sender_v4?;
    let (entries, remainder) = rdata.as_chunks::<NB_ENTRY_LEN>();
    if entries.is_empty() || !remainder.is_empty() {
        return None;
    }
    entries
        .iter()
        .take(MAX_RECORDS)
        .find(|entry| entry[2..6] == ip)
        .map(|entry| u16::from_be_bytes([entry[0], entry[1]]) & NAME_FLAG_GROUP != 0)
}

fn suffix_of(encoded: &[u8]) -> u8 {
    let hi = encoded[NBNS_ENCODED_NAME_LEN - 2] - b'A';
    let lo = encoded[NBNS_ENCODED_NAME_LEN - 1] - b'A';
    (hi << 4) | lo
}

fn push_role(roles: &mut Vec<NbnsRole>, suffix: u8, is_group: bool) {
    if let Some(role) = NbnsRole::from_suffix(suffix, is_group)
        && !roles.contains(&role)
    {
        roles.push(role);
    }
}

/// Iteratively follow bounded backward compression pointers, returning the
/// validated 32-byte encoded name and the offset just past the name at `start`.
fn read_nbns_name(payload: &[u8], start: usize) -> Option<(&[u8], usize)> {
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
    let (encoded, next) = read_nbns_name_at(payload, current)?;
    Some((encoded, return_next.unwrap_or(next)))
}

fn read_nbns_name_at(payload: &[u8], start: usize) -> Option<(&[u8], usize)> {
    let first = *payload.get(start)?;
    if usize::from(first) != NBNS_ENCODED_NAME_LEN {
        return None;
    }
    let encoded_start = start.checked_add(1)?;
    let encoded_end = encoded_start.checked_add(NBNS_ENCODED_NAME_LEN)?;
    let encoded = payload.get(encoded_start..encoded_end)?;
    if !encoded.iter().all(|byte| (b'A'..=b'P').contains(byte)) {
        return None;
    }
    let mut next = encoded_end;
    while next < payload.len() {
        let len = payload[next];
        if len == 0 {
            return Some((encoded, next + 1));
        }
        if len & 0xc0 == 0xc0 {
            if next + 2 > payload.len() {
                return None;
            }
            return Some((encoded, next + 2));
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
    use std::net::IpAddr;

    use super::{NbnsRole, parse_nbns};

    const SENDER: &str = "192.0.2.10";

    fn sender() -> IpAddr {
        SENDER.parse().unwrap()
    }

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

    fn positive_answer(flags: u16, suffix: u8, owner: [u8; 4]) -> Vec<u8> {
        let mut pkt = vec![0x12, 0x34];
        pkt.extend_from_slice(&flags.to_be_bytes());
        pkt.extend_from_slice(&[0, 0, 0, 1, 0, 0, 0, 0]);
        pkt.extend_from_slice(&encode_nbns_name("EXAMPLEDOM", suffix));
        pkt.extend_from_slice(&[0x00, 0x20, 0x00, 0x01, 0, 0, 0, 0]);
        pkt.extend_from_slice(&6u16.to_be_bytes());
        pkt.extend_from_slice(&[0x80, 0x00]);
        pkt.extend_from_slice(&owner);
        pkt
    }

    fn registration(owner: [u8; 4]) -> Vec<u8> {
        let mut pkt = vec![0x12, 0x34, 0x29, 0x10, 0x00, 0x01, 0, 0, 0, 0, 0, 1];
        pkt.extend_from_slice(&encode_nbns_name("FILESRV01", 0x20));
        pkt.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);
        pkt.extend_from_slice(&[0xc0, 0x0c, 0x00, 0x20, 0x00, 0x01, 0, 0, 0x0e, 0x10]);
        pkt.extend_from_slice(&6u16.to_be_bytes());
        pkt.extend_from_slice(&[0x00, 0x00]);
        pkt.extend_from_slice(&owner);
        pkt
    }

    #[test]
    fn parses_nbns_registration_role_without_retaining_name() {
        let pkt = registration([192, 0, 2, 10]);

        let obs = parse_nbns(&pkt, sender()).expect("valid NBNS registration parses");
        assert_eq!(obs.opcode, 5);
        assert_eq!(obs.roles, vec![NbnsRole::FileServer]);
        assert!(!format!("{obs:?}").contains("FILESRV01"));

        for prefix_len in 0..pkt.len() {
            let _ = parse_nbns(&pkt[..prefix_len], sender());
        }
    }

    #[test]
    fn registration_needs_a_complete_sender_owned_nb_record() {
        let full = registration([192, 0, 2, 10]);
        let question_end = 12 + 34 + 4;
        assert!(parse_nbns(&full[..question_end], sender()).is_none());
        assert!(parse_nbns(&full[..full.len() - 1], sender()).is_none());
        assert!(parse_nbns(&registration([198, 51, 100, 7]), sender()).is_none());

        let mut wrong_type = full.clone();
        wrong_type[12 + 34 + 1] = 0x21;
        assert!(parse_nbns(&wrong_type, sender()).is_none());
    }

    #[test]
    fn positive_answer_counts_only_when_the_nb_address_is_the_sender() {
        let own = positive_answer(0x8500, 0x1c, [192, 0, 2, 10]);
        let obs = parse_nbns(&own, sender()).expect("self-owned answer parses");
        assert_eq!(obs.roles, vec![NbnsRole::DomainController]);

        let wins_for_other_host = positive_answer(0x8500, 0x1c, [198, 51, 100, 7]);
        assert!(parse_nbns(&wins_for_other_host, sender()).is_none());
    }

    #[test]
    fn negative_release_and_query_packets_carry_no_roles() {
        let negative = positive_answer(0x8503, 0x1c, [192, 0, 2, 10]);
        assert!(parse_nbns(&negative, sender()).is_none());

        let mut release = vec![0x12, 0x34, 0x30, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        release.extend_from_slice(&encode_nbns_name("FILESRV01", 0x20));
        release.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);
        assert!(parse_nbns(&release, sender()).is_none());

        let mut query = vec![0x12, 0x34, 0x01, 0x10, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        query.extend_from_slice(&encode_nbns_name("EXAMPLEDOM", 0x1c));
        query.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);
        assert!(parse_nbns(&query, sender()).is_none());
    }

    fn node_status(flags: u16) -> Vec<u8> {
        let mut pkt = vec![0x12, 0x34, 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0];
        pkt.extend_from_slice(&encode_nbns_name("*", 0x00));
        pkt.extend_from_slice(&[0x00, 0x21, 0x00, 0x01, 0, 0, 0, 0]);
        let mut rdata = vec![1u8];
        let mut entry = [b' '; 18];
        entry[..9].copy_from_slice(b"FILESRV01");
        entry[15] = 0x20;
        entry[16..18].copy_from_slice(&flags.to_be_bytes());
        rdata.extend_from_slice(&entry);
        pkt.extend_from_slice(&(rdata.len() as u16).to_be_bytes());
        pkt.extend_from_slice(&rdata);
        pkt
    }

    #[test]
    fn node_status_response_reports_responder_roles() {
        let obs = parse_nbns(&node_status(0x0400), sender()).expect("node status parses");
        assert_eq!(obs.roles, vec![NbnsRole::FileServer]);
        let obs = parse_nbns(&node_status(0x6400), sender()).expect("M-node permanent parses");
        assert_eq!(obs.roles, vec![NbnsRole::FileServer]);
    }

    #[test]
    fn group_names_never_establish_unique_name_roles() {
        let with_suffix = |flags: u16, suffix: u8| {
            let mut pkt = node_status(flags);
            let suffix_at = pkt.len() - 3;
            pkt[suffix_at] = suffix;
            pkt
        };
        assert!(parse_nbns(&with_suffix(0x8400, 0x00), sender()).is_none());
        assert!(parse_nbns(&with_suffix(0x8400, 0x20), sender()).is_none());
        let obs = parse_nbns(&with_suffix(0x0400, 0x00), sender()).expect("unique name parses");
        assert_eq!(obs.roles, vec![NbnsRole::Workstation]);

        let mut unique_dc = positive_answer(0x8500, 0x1c, [192, 0, 2, 10]);
        let flags_at = unique_dc.len() - 6;
        unique_dc[flags_at] = 0x00;
        assert!(parse_nbns(&unique_dc, sender()).is_none());

        let mut group_registration = registration([192, 0, 2, 10]);
        let flags_at = group_registration.len() - 6;
        group_registration[flags_at] = 0x80;
        assert!(parse_nbns(&group_registration, sender()).is_none());
    }

    #[test]
    fn node_status_skips_inactive_deregistering_and_conflicting_names() {
        for flags in [0x0000, 0x1400, 0x0C00, 0x1000, 0x0800] {
            assert!(
                parse_nbns(&node_status(flags), sender()).is_none(),
                "flags {flags:#06x}"
            );
        }
    }

    #[test]
    fn rejects_malformed_or_non_nbns_bytes() {
        let mut bad = vec![0x12, 0x34, 0x28, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 1];
        bad.push(32);
        bad.extend_from_slice(&[b'Z'; 32]);
        bad.push(0);
        bad.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);
        assert!(parse_nbns(&bad, sender()).is_none());
        assert!(parse_nbns(b"not-nbns", sender()).is_none());
    }
}

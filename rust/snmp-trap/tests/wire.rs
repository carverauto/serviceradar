//! Builds synthetic trap datagrams.

use snmp_trap::{Inform, Pdu, Trap};

pub const COMMUNITY: &[u8] = b"synthetic";
pub const SYS_UP_TIME: &[u8] = &[0x2b, 6, 1, 2, 1, 1, 3, 0];
pub const SNMP_TRAP_OID: &[u8] = &[0x2b, 6, 1, 6, 3, 1, 1, 4, 1, 0];

pub const INFORM: u8 = 0xa6;
pub const TRAP_V2: u8 = 0xa7;

/// The content of the OID `1.3.6.1.4.1.99999.` and then `arcs`, each below 128.
pub fn vendor_oid(arcs: &[u8]) -> Vec<u8> {
    [&[0x2b, 6, 1, 4, 1, 0x86, 0x8d, 0x1f], arcs].concat()
}

/// The content of any OID of two arcs or more.
pub fn oid(arcs: impl IntoIterator<Item = u32>) -> Vec<u8> {
    let mut arcs = arcs.into_iter().map(u64::from);
    let first = arcs.next().unwrap() * 40 + arcs.next().unwrap();
    let mut content = Vec::new();
    for number in std::iter::once(first).chain(arcs) {
        for shift in (0..5).rev().map(|group| group * 7) {
            if shift == 0 || number >> shift != 0 {
                let more = if shift == 0 { 0 } else { 0x80 };
                content.push((number >> shift & 0x7f) as u8 | more);
            }
        }
    }
    content
}

pub fn element(tag: u8, content: &[u8]) -> Vec<u8> {
    let mut element = vec![tag];
    match u8::try_from(content.len()) {
        Ok(length @ ..128) => element.push(length),
        _ => {
            element.push(0x82);
            element.extend(u16::try_from(content.len()).unwrap().to_be_bytes());
        }
    }
    element.extend(content);
    element
}

pub fn varbind(oid: &[u8], tag: u8, content: &[u8]) -> Vec<u8> {
    element(0x30, &[element(0x06, oid), element(tag, content)].concat())
}

/// The varbinds are one encoded list, so that a test can damage it.
pub fn message(version: u8, pdu_tag: u8, header: &[u8], varbinds: &[u8]) -> Vec<u8> {
    let pdu = [header, &element(0x30, varbinds)].concat();
    element(
        0x30,
        &[
            element(0x02, &[version]),
            element(0x04, COMMUNITY),
            element(pdu_tag, &pdu),
        ]
        .concat(),
    )
}

/// An SNMPv1 trap from agent 192.0.2.7 with an uptime of 4,242 hundredths.
pub fn trap_v1(enterprise: &[u8], generic: u8, specific: &[u8], varbinds: &[u8]) -> Vec<u8> {
    let header = [
        element(0x06, enterprise),
        element(0x40, &[192, 0, 2, 7]),
        element(0x02, &[generic]),
        element(0x02, specific),
        element(0x43, &[0x10, 0x92]),
    ]
    .concat();
    message(0, 0xa4, &header, varbinds)
}

/// An SNMPv2c trap or inform with exactly these varbinds.
pub fn notification(pdu_tag: u8, request_id: &[u8], varbinds: &[u8]) -> Vec<u8> {
    let header = [
        element(0x02, request_id),
        element(0x02, &[0]),
        element(0x02, &[0]),
    ]
    .concat();
    message(1, pdu_tag, &header, varbinds)
}

pub fn trap_v2c(varbinds: &[u8]) -> Vec<u8> {
    notification(TRAP_V2, &[0x10, 0x20], varbinds)
}

/// An inform with one varbind.
pub fn inform(request_id: u8) -> Vec<u8> {
    let varbinds = varbind(&vendor_oid(&[1]), 0x04, b"ethernet7");
    notification(INFORM, &[request_id], &varbinds)
}

pub fn decode_inform(datagram: &[u8]) -> Inform<'_> {
    match Trap::decode(datagram).map(|trap| trap.pdu) {
        Ok(Pdu::Inform(inform)) => inform,
        _ => panic!("the datagram is an inform"),
    }
}

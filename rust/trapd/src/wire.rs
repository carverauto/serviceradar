//! Builds synthetic trap datagrams for tests.

pub const COMMUNITY: &[u8] = b"synthetic";

/// The content of the OID `1.3.6.1.4.1.99999.` and then `arcs`, each below 128.
pub fn vendor_oid(arcs: &[u8]) -> Vec<u8> {
    [&[0x2b, 6, 1, 4, 1, 0x86, 0x8d, 0x1f], arcs].concat()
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

pub fn message(version: u8, pdu_tag: u8, header: &[u8], varbinds: &[Vec<u8>]) -> Vec<u8> {
    let pdu = [header, &element(0x30, &varbinds.concat())].concat();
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
pub fn trap_v1(enterprise: &[u8], generic: u8, specific: &[u8], varbinds: &[Vec<u8>]) -> Vec<u8> {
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

/// An SNMPv2c trap (`0xa7`) or inform (`0xa6`) with exactly these varbinds.
pub fn notification(pdu_tag: u8, varbinds: &[Vec<u8>]) -> Vec<u8> {
    let header = [
        element(0x02, &[0x10, 0x20]),
        element(0x02, &[0]),
        element(0x02, &[0]),
    ]
    .concat();
    message(1, pdu_tag, &header, varbinds)
}

pub fn trap_v2c(varbinds: &[Vec<u8>]) -> Vec<u8> {
    notification(0xa7, varbinds)
}

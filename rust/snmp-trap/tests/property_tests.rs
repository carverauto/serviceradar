//! The decoder compared with the `snmp2` crate over generated input (Hegel).

use crate::wire::{
    COMMUNITY, INFORM, TRAP_V2, element, notification, oid, trap_v1, trap_v2c, varbind,
};
use hegel::TestCase;
use hegel::generators as gs;
use snmp_trap::{Error, Oid, Pdu, Trap, Undecoded, Value, Varbind};

fn any_bytes(tc: &TestCase, min: usize, max: usize) -> Vec<u8> {
    tc.draw(gs::binary().min_size(min).max_size(max))
}

/// An OID below 1.3.6.1.4.1.99999 with arcs of any size, encoded.
fn any_oid(tc: &TestCase) -> Vec<u8> {
    let arcs = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(6));
    oid([1, 3, 6, 1, 4, 1, 99999].into_iter().chain(arcs))
}

/// A varbind of any type with any valid content: the encoded varbind and the
/// content of its value.
fn any_varbind(tc: &TestCase) -> (Vec<u8>, Vec<u8>) {
    let (tag, content) = match tc.draw(gs::integers::<u8>().max_value(12)) {
        0 => (0x02, any_bytes(tc, 1, 8)),
        1 => (0x04, any_bytes(tc, 0, 300)),
        2 => (0x05, Vec::new()),
        3 => (0x06, any_oid(tc)),
        4 => (0x40, any_bytes(tc, 4, 4)),
        5 => (0x41, any_bytes(tc, 1, 4)),
        6 => (0x42, any_bytes(tc, 1, 4)),
        7 => (0x43, any_bytes(tc, 1, 4)),
        8 => (0x44, any_bytes(tc, 0, 40)),
        9 => (0x46, any_bytes(tc, 1, 8)),
        10 => (0x80, Vec::new()),
        11 => (0x81, Vec::new()),
        _ => (0x82, Vec::new()),
    };
    (varbind(&any_oid(tc), tag, &content), content)
}

fn any_varbinds(tc: &TestCase) -> Vec<(Vec<u8>, Vec<u8>)> {
    let count = tc.draw(gs::integers::<usize>().max_value(8));
    (0..count).map(|_| any_varbind(tc)).collect()
}

fn encoded(varbinds: &[(Vec<u8>, Vec<u8>)]) -> Vec<u8> {
    varbinds.iter().flat_map(|(v, _)| v).copied().collect()
}

/// Changes up to three bytes and cuts the end off.
fn damage(tc: &TestCase, bytes: &mut Vec<u8>) {
    let changes = tc.draw(gs::integers::<usize>().max_value(3));
    for _ in 0..changes.min(bytes.len()) {
        let at = tc.draw(gs::integers::<usize>().max_value(bytes.len() - 1));
        bytes[at] = tc.draw(gs::integers::<u8>());
    }
    if tc.draw(gs::booleans()) {
        bytes.truncate(tc.draw(gs::integers::<usize>().max_value(bytes.len())));
    }
}

fn same_oid(ours: Oid<'_>, theirs: &snmp2::Oid<'_>) -> bool {
    // An OID without content is read as 0.0.
    let theirs = match theirs.as_bytes() {
        [] => &[0],
        content => content,
    };
    oid(ours.arcs()) == theirs
}

fn same_value(ours: &Value<'_>, theirs: &snmp2::Value<'_>) -> bool {
    match (ours, theirs) {
        (Value::Integer(a), snmp2::Value::Integer(b)) => a == b,
        (Value::OctetString(a), snmp2::Value::OctetString(b))
        | (Value::Opaque(a), snmp2::Value::Opaque(b)) => a == b,
        (Value::ObjectIdentifier(a), snmp2::Value::ObjectIdentifier(b)) => same_oid(*a, b),
        (Value::IpAddress(a), snmp2::Value::IpAddress(b)) => a.octets() == *b,
        (Value::Counter32(a), snmp2::Value::Counter32(b))
        | (Value::Unsigned32(a), snmp2::Value::Unsigned32(b))
        | (Value::TimeTicks(a), snmp2::Value::Timeticks(b)) => a == b,
        (Value::Counter64(a), snmp2::Value::Counter64(b)) => a == b,
        (Value::Null, snmp2::Value::Null)
        | (Value::NoSuchObject, snmp2::Value::NoSuchObject)
        | (Value::NoSuchInstance, snmp2::Value::NoSuchInstance)
        | (Value::EndOfMibView, snmp2::Value::EndOfMibView) => true,
        _ => false,
    }
}

fn assert_same_varbind(ours: &Varbind<'_>, theirs: &(snmp2::Oid<'_>, snmp2::Value<'_>)) {
    let (oid, value) = theirs;
    assert!(same_oid(ours.oid, oid), "{} is not {oid:?}", ours.oid);
    assert!(
        same_value(&ours.value, value),
        "{:?} is not {value:?}",
        ours.value
    );
}

fn assert_same_header(ours: &Trap<'_>, theirs: &snmp2::Pdu<'_>) {
    match &ours.pdu {
        Pdu::TrapV1(ours) => {
            let theirs = theirs.v1_trap_info.as_ref().expect("an SNMPv1 trap");
            assert!(same_oid(ours.enterprise, &theirs.enterprise));
            assert_eq!(ours.agent_address, theirs.agent_addr);
            assert_eq!(ours.generic_trap, theirs.generic_trap);
            assert_eq!(ours.specific_trap, theirs.specific_trap);
            assert_eq!(ours.uptime, theirs.timestamp);
        }
        Pdu::TrapV2 => assert_eq!(theirs.message_type, snmp2::MessageType::Trap),
        Pdu::Inform(ours) => {
            assert_eq!(theirs.message_type, snmp2::MessageType::InformRequest);
            assert_eq!(ours.request_id, i64::from(theirs.req_id));
        }
    }
}

fn any_datagram(tc: &TestCase, varbinds: &[u8]) -> Vec<u8> {
    match tc.draw(gs::integers::<u8>().max_value(2)) {
        0 => trap_v1(
            &any_oid(tc),
            tc.draw(gs::integers::<u8>()),
            &any_bytes(tc, 1, 4),
            varbinds,
        ),
        1 => notification(TRAP_V2, &any_bytes(tc, 1, 4), varbinds),
        _ => notification(INFORM, &any_bytes(tc, 1, 4), varbinds),
    }
}

#[hegel::test]
fn every_valid_trap_is_read_as_snmp2_reads_it(tc: TestCase) {
    let varbinds = any_varbinds(&tc);
    let datagram = any_datagram(&tc, &encoded(&varbinds));

    let ours = Trap::decode(&datagram).unwrap();
    let theirs = snmp2::Pdu::from_bytes(&datagram).unwrap();
    assert_same_header(&ours, &theirs);

    let ours: Vec<_> = ours.varbinds.map(Result::unwrap).collect();
    let theirs: Vec<_> = theirs.varbinds.collect();
    assert_eq!(ours.len(), varbinds.len());
    assert_eq!(theirs.len(), varbinds.len());
    for ((ours, theirs), (_, content)) in ours.iter().zip(&theirs).zip(&varbinds) {
        assert_same_varbind(ours, theirs);
        assert_eq!(ours.content, &content[..]);
    }
}

/// A varbind that cannot be read, encoded: a pair with the wrong tag, an OID that
/// ends inside an arc, an IP address that is not four octets, or a length that runs
/// past the end of the list.
fn unreadable_varbind(tc: &TestCase) -> Vec<u8> {
    match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => element(
            0x31,
            &[element(0x06, &any_oid(tc)), element(0x05, &[])].concat(),
        ),
        1 => varbind(&[any_oid(tc), vec![0x81]].concat(), 0x05, &[]),
        2 => {
            let length = tc.draw(gs::integers::<usize>().max_value(7));
            let length = if length < 4 { length } else { length + 1 };
            varbind(&any_oid(tc), 0x40, &any_bytes(tc, length, length))
        }
        _ => vec![0x30, 0x82, 0xff, 0xff],
    }
}

/// The varbinds before the damage are the ones `snmp2` reads in the undamaged
/// prefix, and the bytes left are those of the damaged varbind, the varbinds after
/// it and the bytes that follow the list, all known from how the PDU was built.
#[hegel::test]
fn a_damaged_varbind_list_is_read_up_to_the_damage(tc: TestCase) {
    let before = any_varbinds(&tc);
    let damaged = unreadable_varbind(&tc);
    let after = encoded(&any_varbinds(&tc));
    let trailer = any_bytes(&tc, 0, 8);

    let list = [encoded(&before), damaged.clone(), after.clone()].concat();
    let pdu = [
        element(0x02, &[0x10, 0x20]),
        element(0x02, &[0]),
        element(0x02, &[0]),
        element(0x30, &list),
        trailer.clone(),
    ]
    .concat();
    let datagram = element(
        0x30,
        &[
            element(0x02, &[1]),
            element(0x04, COMMUNITY),
            element(TRAP_V2, &pdu),
        ]
        .concat(),
    );

    let prefix = trap_v2c(&encoded(&before));
    let theirs: Vec<_> = snmp2::Pdu::from_bytes(&prefix).unwrap().varbinds.collect();
    assert_eq!(theirs.len(), before.len());

    let mut varbinds = Trap::decode(&datagram).unwrap().varbinds;
    for ((_, content), theirs) in before.iter().zip(&theirs) {
        let ours = varbinds.next().expect("a varbind before the damage");
        let ours = ours.expect("a readable varbind before the damage");
        assert_same_varbind(&ours, theirs);
        assert_eq!(ours.content, &content[..]);
    }
    assert_eq!(
        varbinds.next(),
        Some(Err(Undecoded {
            position: before.len() + 1,
            bytes_left: damaged.len() + after.len() + trailer.len(),
        }))
    );
    assert_eq!(varbinds.next(), None);
}

/// `difference_tests` has the reasons for the differences that are allowed here.
#[hegel::test]
fn a_damaged_datagram_is_read_as_snmp2_reads_it_or_refused(tc: TestCase) {
    let mut datagram = any_datagram(&tc, &encoded(&any_varbinds(&tc)));
    damage(&tc, &mut datagram);

    match (Trap::decode(&datagram), snmp2::Pdu::from_bytes(&datagram)) {
        (Ok(ours), Ok(theirs)) => {
            assert_same_header(&ours, &theirs);
            assert!(ours.varbinds.count() <= datagram.len());
        }
        (Err(error), Ok(_)) => assert!(
            matches!(
                error,
                Error::NotATrap | Error::ObjectIdentifier | Error::Range
            ),
            "{error}"
        ),
        (Ok(ours), Err(error)) => assert!(
            matches!(
                (&ours.pdu, &error),
                (_, snmp2::Error::ValueOutOfRange) | (Pdu::TrapV1(_), snmp2::Error::AsnWrongType)
            ),
            "{error:?}"
        ),
        (Err(_), Err(_)) => {}
    }
}

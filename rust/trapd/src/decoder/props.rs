//! The decoder compared with the `snmp2` crate over generated input (Hegel).

use super::wire::{trap_v1, trap_v2c, varbind, vendor_oid};
use super::*;
use hegel::TestCase;
use hegel::generators as gs;

/// A varbind of any type with any valid content, encoded.
fn any_varbind(tc: &TestCase) -> Vec<u8> {
    let oid = vendor_oid(&tc.draw(gs::vecs(gs::integers::<u8>().max_value(127)).max_size(6)));
    let bytes = |min, max| tc.draw(gs::binary().min_size(min).max_size(max));
    let (tag, content) = match tc.draw(gs::integers::<u8>().max_value(9)) {
        0 => (0x02, bytes(1, 8)),
        1 => (0x04, bytes(0, 300)),
        2 => (0x05, Vec::new()),
        3 => (0x06, oid.clone()),
        4 => (0x40, bytes(4, 4)),
        5 => (0x41, bytes(1, 4)),
        6 => (0x42, bytes(1, 4)),
        7 => (0x43, bytes(1, 4)),
        8 => (0x44, bytes(0, 40)),
        _ => (0x46, bytes(1, 8)),
    };
    varbind(&oid, tag, &content)
}

fn any_varbinds(tc: &TestCase) -> Vec<Vec<u8>> {
    let count = tc.draw(gs::integers::<usize>().max_value(8));
    (0..count).map(|_| any_varbind(tc)).collect()
}

fn same_value(ours: &Value<'_>, theirs: &snmp2::Value<'_>) -> bool {
    match (ours, theirs) {
        (Value::Integer(a), snmp2::Value::Integer(b)) => a == b,
        (Value::OctetString(a), snmp2::Value::OctetString(b))
        | (Value::Opaque(a), snmp2::Value::Opaque(b)) => a == b,
        (Value::ObjectIdentifier(a), snmp2::Value::ObjectIdentifier(b)) => {
            a.as_bytes() == b.as_bytes()
        }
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

fn assert_same(ours: &Varbind<'_>, theirs: &(snmp2::Oid<'_>, snmp2::Value<'_>)) {
    let (oid, value) = theirs;
    assert_eq!(ours.oid.as_bytes(), oid.as_bytes());
    assert!(
        same_value(&ours.value, value),
        "{:?} is not {value:?}",
        ours.value
    );
}

#[hegel::test]
fn every_varbind_of_a_valid_trap_is_read_as_snmp2_reads_it(tc: TestCase) {
    let varbinds = any_varbinds(&tc);
    let datagram = if tc.draw(gs::booleans()) {
        trap_v1(&vendor_oid(&[7]), 6, &[1], &varbinds)
    } else {
        trap_v2c(&varbinds)
    };

    let trap = Trap::decode(&datagram).unwrap();
    let ours: Vec<_> = trap.varbinds.map(Result::unwrap).collect();
    let theirs: Vec<_> = snmp2::Pdu::from_bytes(&datagram)
        .unwrap()
        .varbinds
        .collect();

    assert_eq!(ours.len(), varbinds.len());
    assert_eq!(theirs.len(), varbinds.len());
    for (ours, theirs) in ours.iter().zip(&theirs) {
        assert_same(ours, theirs);
    }
}

/// Whatever the bytes, the decoder does not panic, reads nothing that `snmp2`
/// reads differently, and accounts for every byte.
#[hegel::test]
fn a_damaged_varbind_list_is_read_up_to_the_damage(tc: TestCase) {
    let mut list = any_varbinds(&tc).concat();
    let changes = tc.draw(gs::integers::<usize>().max_value(3));
    for _ in 0..changes.min(list.len()) {
        let at = tc.draw(gs::integers::<usize>().max_value(list.len() - 1));
        list[at] = tc.draw(gs::integers::<u8>());
    }
    list.truncate(tc.draw(gs::integers::<usize>().max_value(list.len())));

    let mut theirs = snmp2::Varbinds::from_bytes(&list);
    let mut bytes_read = 0;
    let mut position = 0;
    let mut ours = Varbinds::new(&list);
    while let Some(varbind) = ours.next() {
        position += 1;
        match varbind {
            Ok(varbind) => {
                assert_same(&varbind, &theirs.next().expect("snmp2 reads it too"));
                bytes_read = list.len() - ours.list.bytes_left();
            }
            Err(undecoded) => {
                assert_eq!(undecoded.position, position);
                assert_eq!(undecoded.bytes_left, list.len() - bytes_read);
                assert!(ours.next().is_none());
                bytes_read = list.len();
            }
        }
    }
    assert_eq!(bytes_read, list.len());
}

#[hegel::test]
fn any_bytes_are_decoded_or_refused(tc: TestCase) {
    let mut datagram = trap_v2c(&any_varbinds(&tc));
    let at = tc.draw(gs::integers::<usize>().max_value(datagram.len() - 1));
    datagram[at] = tc.draw(gs::integers::<u8>());
    if let Ok(trap) = Trap::decode(&datagram) {
        assert!(trap.varbinds.clone().count() <= datagram.len());
        let _ = (trap.oid().map(|oid| oid.to_string()), trap.uptime());
    }
}

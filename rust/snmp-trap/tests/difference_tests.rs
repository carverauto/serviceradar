//! Where the decoder and `snmp2` differ on purpose, and why.

use crate::wire::{
    COMMUNITY, INFORM, TRAP_V2, element, message, notification, oid, trap_v2c, varbind,
    vendor_oid,
};
use snmp_trap::{Pdu, Trap, Type, Undecoded, Value};

/// `snmp2` ends the list at a varbind that it cannot read as if the trap held no
/// more, so nobody learns that the trap is incomplete.
#[test]
fn a_varbind_that_neither_can_read_is_reported() {
    let good = varbind(&vendor_oid(&[1]), 0x02, &[42]);
    let bad = varbind(&vendor_oid(&[2]), 0x40, &[192, 0]);
    let datagram = trap_v2c(&[&good[..], &bad, &good].concat());

    let theirs = snmp2::Pdu::from_bytes(&datagram).unwrap().varbinds;
    assert_eq!(theirs.count(), 1);

    let ours = Trap::decode(&datagram).unwrap().varbinds.last();
    let bytes_left = bad.len() + good.len();
    assert_eq!(
        ours,
        Some(Err(Undecoded {
            position: 2,
            bytes_left
        }))
    );
}

#[test]
fn varbinds_that_only_snmp2_accepts_are_reported() {
    let oid = vendor_oid(&[1]);
    let value = element(0x02, &[42]);
    for (bad, why) in [
        (
            varbind(&oid, 0x41, &[1, 0, 0, 0, 5]),
            "snmp2 cuts a counter over 32 bits, which gives a wrong number",
        ),
        (
            element(0x30, &[&element(0x06, &oid)[..], &value, &value].concat()),
            "snmp2 leaves out what follows the value, which loses data",
        ),
        (
            varbind(&oid, 0x30, &value),
            "a SEQUENCE is not a value type of SNMP",
        ),
        (
            varbind(&[0x2b, 6, 0x86], 0x05, &[]),
            "the OID ends inside an arc",
        ),
        (
            varbind(&[0x2b, 0x80, 6], 0x05, &[]),
            "padding would give one OID two encodings, and a lookup by bytes would miss",
        ),
        (
            varbind(&[&[0x2b][..], &[1; 127]].concat(), 0x05, &[]),
            "SNMP allows 128 arcs, which bounds the work of a lookup",
        ),
    ] {
        let datagram = trap_v2c(&bad);
        let theirs = snmp2::Pdu::from_bytes(&datagram).unwrap().varbinds;
        assert_eq!(theirs.count(), 1, "{why}");
        let ours: Vec<_> = Trap::decode(&datagram).unwrap().varbinds.collect();
        assert_eq!(
            ours,
            [Err(Undecoded {
                position: 1,
                bytes_left: bad.len()
            })],
            "{why}"
        );
    }
}

/// A list, or a PDU, with a length that is too short leaves varbinds behind it.
/// `snmp2` does not mention them, so the trap looks complete.
#[test]
fn bytes_between_the_varbind_list_and_the_end_of_the_message_are_reported() {
    let good = varbind(&vendor_oid(&[1]), 0x02, &[42]);
    let bad = varbind(&vendor_oid(&[2]), 0x40, &[192, 0]);
    let header = [element(2, &[1]), element(2, &[0]), element(2, &[0])].concat();
    for (list, after_list, after_pdu, decoded, bytes_left) in [
        (&good, &[][..], &[][..], 1, 0),
        (&good, &good, &[], 1, good.len()),
        (&good, &[], &good, 1, good.len()),
        (&good, &good, &bad, 1, good.len() + bad.len()),
        (&bad, &good, &good, 0, bad.len() + 2 * good.len()),
    ] {
        let pdu = [&header, &element(0x30, list)[..], after_list].concat();
        let version = element(0x02, &[1]);
        let community = element(0x04, COMMUNITY);
        let fields = [&version, &community, &element(TRAP_V2, &pdu)[..], after_pdu].concat();
        // Padding after the message is not a part of it.
        let datagram = [element(0x30, &fields), vec![0; 4]].concat();

        let theirs = snmp2::Pdu::from_bytes(&datagram).unwrap().varbinds;
        assert_eq!(theirs.count(), decoded);

        let mut ours = Trap::decode(&datagram).unwrap().varbinds;
        assert_eq!(ours.by_ref().take(decoded).flatten().count(), decoded);
        let undecoded = (bytes_left > 0).then_some(Err(Undecoded {
            position: decoded + 1,
            bytes_left,
        }));
        assert_eq!(ours.next(), undecoded);
        assert_eq!(ours.next(), None);
    }
}

/// These headers break the standard, but the trap can still be read, and a trap
/// that can be read is not thrown away.
#[test]
fn headers_that_only_snmp2_refuses_are_accepted() {
    let list = varbind(&vendor_oid(&[1]), 0x02, &[42]);
    let wide_request_id = notification(INFORM, &[1, 0, 0, 0, 5], &list);
    let error_status = [element(2, &[1]), element(2, &[0xff]), element(2, &[0])].concat();
    let negative_status = message(1, TRAP_V2, &error_status, &list);
    let v1_header = [
        element(0x06, &vendor_oid(&[7])),
        element(0x40, &[192, 0, 2, 7]),
        element(0x02, &[2]),
        element(0x02, &[0]),
        element(0x43, &[1]),
    ]
    .concat();
    let v1_trap_in_v2c = message(1, 0xa4, &v1_header, &list);

    for datagram in [&wide_request_id, &negative_status, &v1_trap_in_v2c] {
        assert!(snmp2::Pdu::from_bytes(datagram).is_err());
        let mut varbinds = Trap::decode(datagram).unwrap().varbinds;
        let varbind = varbinds.next().unwrap().unwrap();
        assert_eq!(oid(varbind.oid.arcs()), vendor_oid(&[1]));
        assert_eq!(varbind.value_type, Type::Integer);
        assert_eq!(varbind.value, Value::Integer(42));
        assert_eq!(varbinds.next(), None);
    }
    let Pdu::Inform(inform) = Trap::decode(&wide_request_id).unwrap().pdu else {
        panic!("an inform");
    };
    assert_eq!(inform.request_id, 0x1_0000_0005);
}

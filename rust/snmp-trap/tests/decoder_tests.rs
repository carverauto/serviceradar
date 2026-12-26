use crate::wire::{
    INFORM, SNMP_TRAP_OID, SYS_UP_TIME, TRAP_V2, element, message, notification, trap_v1, trap_v2c,
    varbind, vendor_oid,
};
use snmp_trap::{Error, Pdu, Trap, Type, Undecoded, Value, Varbind, Version};
use std::net::Ipv4Addr;

fn error(datagram: &[u8]) -> Error {
    Trap::decode(datagram).err().expect("datagram is refused")
}

fn varbinds(datagram: &[u8]) -> Vec<Result<Varbind<'_>, Undecoded>> {
    Trap::decode(datagram).unwrap().varbinds.collect()
}

fn values(datagram: &[u8]) -> Vec<Result<Value<'_>, Undecoded>> {
    varbinds(datagram)
        .into_iter()
        .map(|varbind| varbind.map(|varbind| varbind.value))
        .collect()
}

#[test]
fn v1_traps_keep_their_header_and_get_the_trap_oid_of_rfc_3584() {
    let enterprise = vendor_oid(&[7]);
    for (generic, specific, expected) in [
        (0, &[0][..], Some("1.3.6.1.6.3.1.1.5.1")),
        (1, &[0], Some("1.3.6.1.6.3.1.1.5.2")),
        (2, &[0], Some("1.3.6.1.6.3.1.1.5.3")),
        (3, &[0], Some("1.3.6.1.6.3.1.1.5.4")),
        (4, &[0], Some("1.3.6.1.6.3.1.1.5.5")),
        (5, &[0], Some("1.3.6.1.6.3.1.1.5.6")),
        (6, &[1, 44], Some("1.3.6.1.4.1.99999.7.0.300")),
        (6, &[0xff], None),
        (7, &[0], None),
    ] {
        let datagram = trap_v1(&enterprise, generic, specific, &[]);
        let trap = Trap::decode(&datagram).unwrap();
        assert_eq!(
            trap.oid().map(|oid| oid.to_string()).as_deref(),
            expected,
            "generic trap {generic}"
        );
        assert_eq!(trap.uptime(), Some(4242));
        assert_eq!(trap.version, Version::V1);
        let Pdu::TrapV1(header) = &trap.pdu else {
            panic!("an SNMPv1 trap");
        };
        assert_eq!(header.enterprise.to_string(), "1.3.6.1.4.1.99999.7");
        assert_eq!(header.agent_address, Ipv4Addr::new(192, 0, 2, 7));
        assert_eq!(header.generic_trap, i64::from(generic));
    }
}

#[test]
fn v2c_traps_and_informs_name_themselves_in_their_varbinds() {
    let varbinds = [
        varbind(SYS_UP_TIME, 0x43, &[1, 0]),
        varbind(SNMP_TRAP_OID, 0x06, &vendor_oid(&[0, 5])),
    ]
    .concat();
    for pdu_tag in [TRAP_V2, INFORM] {
        let datagram = notification(pdu_tag, &[0x10, 0x20], &varbinds);
        let trap = Trap::decode(&datagram).unwrap();
        assert_eq!(trap.oid().unwrap().to_string(), "1.3.6.1.4.1.99999.0.5");
        assert_eq!(trap.uptime(), Some(256));
        assert_eq!(trap.version, Version::V2c);
        match trap.pdu {
            Pdu::Inform(inform) => {
                assert_eq!((pdu_tag, inform.request_id), (INFORM, 0x1020));
            }
            Pdu::TrapV2 => assert_eq!(pdu_tag, TRAP_V2),
            Pdu::TrapV1(_) => panic!("not an SNMPv1 trap"),
        }
    }

    let datagram = trap_v2c(&varbind(SNMP_TRAP_OID, 0x04, b"not an OID"));
    let trap = Trap::decode(&datagram).unwrap();
    assert!(trap.oid().is_none());
    assert!(trap.uptime().is_none());
}

#[test]
fn datagrams_that_are_not_traps_are_refused() {
    let whole = trap_v1(&vendor_oid(&[7]), 2, &[0], &[]);
    for length in 0..whole.len() {
        assert_eq!(
            error(&whole[..length]),
            Error::Truncated,
            "{length} bytes of the datagram"
        );
    }
    let header = [element(2, &[1]), element(2, &[0]), element(2, &[0])].concat();
    assert_eq!(error(&message(1, 0xa2, &header, &[])), Error::NotATrap);
    assert_eq!(
        error(&message(3, TRAP_V2, &header, &[])),
        Error::UnsupportedVersion
    );
    // The indefinite length form.
    assert_eq!(error(&[0x30, 0x80, 0, 0]), Error::Length);
    // More length octets than any length needs.
    assert_eq!(error(&[&[0x30, 0x89][..], &[0; 9]].concat()), Error::Length);
    // The longest length that can be written.
    assert_eq!(
        error(&[&[0x30, 0x88][..], &[0xff; 8]].concat()),
        Error::Truncated
    );
}

#[test]
fn a_varbind_that_cannot_be_decoded_ends_the_list_with_its_position() {
    let oid = vendor_oid(&[1]);
    let good = varbind(&oid, 0x02, &[42]);
    for bad in [
        varbind(&oid, 0x40, &[192, 0]),      // short address
        varbind(&oid, 0x02, &[]),            // integer without octets
        varbind(&oid, 0x02, &[1; 9]),        // integer over 64 bits
        varbind(&oid, 0x46, &[1; 9]),        // counter over 64 bits
        varbind(&oid, 0x05, &[0]),           // NULL with content
        varbind(&oid, 0x01, &[1]),           // not a value type
        element(0x30, &element(0x06, &oid)), // no value
        element(0x04, b"not a varbind"),
        element(0x30, &[0x06, 0x7f, 0x2b]), // OID longer than its varbind
    ] {
        let list = [&good[..], &good, &bad, &good, &good].concat();
        assert_eq!(
            values(&trap_v2c(&list)),
            [
                Ok(Value::Integer(42)),
                Ok(Value::Integer(42)),
                Err(Undecoded {
                    position: 3,
                    bytes_left: bad.len() + 2 * good.len(),
                }),
            ],
            "{bad:02x?}"
        );
    }
}

#[test]
fn a_varbind_keeps_its_type_and_the_bytes_that_were_sent() {
    let oid = vendor_oid(&[1]);
    for (tag, content, value_type, value) in [
        // One octet more than the number needs.
        (0x02, &[0, 7][..], Type::Integer, Value::Integer(7)),
        (0x02, &[0xff, 0x7f], Type::Integer, Value::Integer(-129)),
        (
            0x04,
            &[2, 0, 0x5e, 0x10, 0, 1],
            Type::OctetString,
            Value::OctetString(&[2, 0, 0x5e, 0x10, 0, 1]),
        ),
        (0x05, &[], Type::Null, Value::Null),
        (
            0x40,
            &[192, 0, 2, 3],
            Type::IpAddress,
            Value::IpAddress(Ipv4Addr::new(192, 0, 2, 3)),
        ),
        (
            0x41,
            &[0, 0xff, 0xff, 0xff, 0xff],
            Type::Counter32,
            Value::Counter32(u32::MAX),
        ),
        // Without the leading zero octet that BER asks for.
        (
            0x42,
            &[0xff, 0xff, 0xff, 0xfe],
            Type::Unsigned32,
            Value::Unsigned32(u32::MAX - 1),
        ),
        (0x43, &[42], Type::TimeTicks, Value::TimeTicks(42)),
        (0x44, &[1, 2], Type::Opaque, Value::Opaque(&[1, 2])),
        (
            0x46,
            &[0xff; 8],
            Type::Counter64,
            Value::Counter64(u64::MAX),
        ),
        (
            0x46,
            &[0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff],
            Type::Counter64,
            Value::Counter64(u64::MAX),
        ),
        (0x80, &[], Type::NoSuchObject, Value::NoSuchObject),
        (0x81, &[], Type::NoSuchInstance, Value::NoSuchInstance),
        (0x82, &[], Type::EndOfMibView, Value::EndOfMibView),
    ] {
        let datagram = trap_v2c(&varbind(&oid, tag, content));
        let varbind = varbinds(&datagram)[0].unwrap();
        assert_eq!(varbind.oid.to_string(), "1.3.6.1.4.1.99999.1");
        assert_eq!(
            (varbind.value_type, varbind.value, varbind.content),
            (value_type, value, content)
        );
    }
}

#[test]
fn a_community_varbind_shows_its_type_and_nothing_else() {
    let community = [0x2b, 6, 1, 6, 3, 18, 1, 4, 0];
    for (tag, value_type) in [
        (0x04, Type::OctetString),
        (0x44, Type::Opaque),
        (0x06, Type::ObjectIdentifier),
    ] {
        let datagram = trap_v2c(&varbind(&community, tag, b"invented"));
        let varbind = varbinds(&datagram)[0].unwrap();
        assert_eq!(varbind.oid.to_string(), "1.3.6.1.6.3.18.1.4.0");
        assert_eq!(
            (varbind.value_type, varbind.value, varbind.content),
            (value_type, Value::Withheld, &[][..])
        );
    }
}

#[test]
fn object_identifiers_are_written_in_dotted_form() {
    for (content, expected) in [
        (&[][..], "0.0"),
        (&[0], "0.0"),
        (&[0x2b, 6, 1], "1.3.6.1"),
        (&[0x2b, 0x8f, 0xff, 0xff, 0xff, 0x7f], "1.3.4294967295"),
        // The first arc 2 allows any second arc.
        (&[0x88, 0x37, 1], "2.999.1"),
        (&[0x90, 0x80, 0x80, 0x80, 0x4f], "2.4294967295"),
    ] {
        let datagram = trap_v2c(&varbind(&vendor_oid(&[1]), 0x06, content));
        let [Ok(Value::ObjectIdentifier(oid))] = values(&datagram)[..] else {
            panic!("{content:02x?} is an OID");
        };
        assert_eq!(oid.to_string(), expected);
    }
}

#[test]
fn object_identifiers_have_at_most_128_arcs_of_32_bits() {
    // The first octet holds two arcs.
    let longest = [&[0x2b][..], &[1; 126]].concat();
    let datagram = trap_v2c(&varbind(&longest, 0x05, &[]));
    assert_eq!(values(&datagram), [Ok(Value::Null)]);

    for content in [
        [&[0x2b][..], &[1; 127]].concat(),
        vec![0x2b, 0x90, 0x80, 0x80, 0x80, 0],
        vec![0x90, 0x80, 0x80, 0x80, 0x50],
        [&[0x2b][..], &[0xff; 20], &[1]].concat(),
    ] {
        let list = varbind(&content, 0x05, &[]);
        assert_eq!(
            values(&trap_v2c(&list)),
            [Err(Undecoded {
                position: 1,
                bytes_left: list.len(),
            })],
            "{content:02x?}"
        );
    }
}

#[test]
fn every_varbind_of_the_largest_datagram_is_decoded() {
    let small = varbind(&vendor_oid(&[1]), 0x02, &[42]);
    let mut list = small.repeat(3_000);
    let headers = trap_v2c(&list).len() - list.len();
    // Two long-form lengths and the OID of the varbind that fills the rest.
    let filler = 65_507 - headers - list.len() - (4 + 11 + 4);
    list.extend(varbind(&vendor_oid(&[2]), 0x04, &vec![0xab; filler]));
    let datagram = trap_v2c(&list);
    assert_eq!(datagram.len(), 65_507);

    let varbinds = varbinds(&datagram);
    assert_eq!(varbinds.len(), 3_001);
    assert_eq!(varbinds.last().unwrap().unwrap().content.len(), filler);
}

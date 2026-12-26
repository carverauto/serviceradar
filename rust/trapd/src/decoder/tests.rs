use super::wire::{element, message, notification, trap_v1, trap_v2c, varbind, vendor_oid};
use super::*;

const SYS_UP_TIME: &[u8] = &[0x2b, 6, 1, 2, 1, 1, 3, 0];
const SNMP_TRAP_OID: &[u8] = &[0x2b, 6, 1, 6, 3, 1, 1, 4, 1, 0];

fn error(datagram: &[u8]) -> Error {
    Trap::decode(datagram).err().expect("datagram is refused")
}

fn values(datagram: &[u8]) -> Vec<Result<Value<'_>, Undecoded>> {
    Trap::decode(datagram)
        .unwrap()
        .varbinds
        .map(|varbind| varbind.map(|varbind| varbind.value))
        .collect()
}

#[test]
fn v1_traps_get_the_trap_oid_of_rfc_3584() {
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
    }
}

#[test]
fn v2c_traps_and_informs_name_themselves_in_their_varbinds() {
    let varbinds = [
        varbind(SYS_UP_TIME, 0x43, &[1, 0]),
        varbind(SNMP_TRAP_OID, 0x06, &vendor_oid(&[0, 5])),
    ];
    for pdu_tag in [0xa7, 0xa6] {
        let datagram = notification(pdu_tag, &varbinds);
        let trap = Trap::decode(&datagram).unwrap();
        assert_eq!(trap.oid().unwrap().to_string(), "1.3.6.1.4.1.99999.0.5");
        assert_eq!(trap.uptime(), Some(256));
        assert_eq!(matches!(trap.pdu, Pdu::Inform), pdu_tag == 0xa6);
    }

    let datagram = trap_v2c(&[varbind(SNMP_TRAP_OID, 0x04, b"not an OID")]);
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
    assert_eq!(error(&message(0, 0xa6, &header, &[])), Error::NotATrap);
    assert_eq!(error(&message(0, 0xa7, &header, &[])), Error::NotATrap);
    let mut v1_in_v2c = trap_v1(&vendor_oid(&[7]), 2, &[0], &[]);
    v1_in_v2c[4] = 1;
    assert_eq!(error(&v1_in_v2c), Error::NotATrap);
    assert_eq!(
        error(&message(3, 0xa7, &header, &[])),
        Error::UnsupportedVersion
    );
    // The indefinite length form.
    assert_eq!(error(&[0x30, 0x80, 0, 0]), Error::Length);
}

#[test]
fn a_varbind_that_cannot_be_decoded_ends_the_list_with_its_position() {
    let oid = vendor_oid(&[1]);
    let good = varbind(&oid, 0x02, &[42]);
    let nested = element(0x30, &element(0x04, b"inner"));
    for bad in [
        varbind(&oid, 0x40, &[192, 0]),          // short address
        varbind(&oid, 0x02, &[]),                // integer without octets
        varbind(&oid, 0x02, &[1; 9]),            // integer over 64 bits
        varbind(&oid, 0x41, &[1, 0, 0, 0, 0]),   // counter over 32 bits
        varbind(&oid, 0x46, &[1; 9]),            // counter over 64 bits
        varbind(&oid, 0x05, &[0]),               // NULL with content
        varbind(&oid, 0x30, &nested),            // not a value type
        varbind(&oid, 0x06, &[0x2b, 0x86]),      // OID ends inside an arc
        varbind(&[0x2b, 0x80, 0x06], 0x05, &[]), // OID arc padded with zeros
        varbind(&[&[0x2b][..], &[0xff; 10], &[1]].concat(), 0x05, &[]), // arc over 64 bits
        element(0x30, &element(0x06, &oid)),     // no value
        element(0x30, &[&good[2..], &[0x05, 0]].concat()), // two values
        element(0x04, b"not a varbind"),
    ] {
        let varbinds = [
            good.clone(),
            good.clone(),
            bad.clone(),
            good.clone(),
            good.clone(),
        ];
        assert_eq!(
            values(&trap_v2c(&varbinds)),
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
fn numbers_are_read_as_their_senders_meant_them() {
    let oid = vendor_oid(&[1]);
    for (tag, content, expected) in [
        (0x02, &[0xff, 0x7f][..], Value::Integer(-129)),
        (
            0x41,
            &[0, 0xff, 0xff, 0xff, 0xff],
            Value::Counter32(u32::MAX),
        ),
        // Without the leading zero octet that BER asks for.
        (
            0x42,
            &[0xff, 0xff, 0xff, 0xfe],
            Value::Unsigned32(u32::MAX - 1),
        ),
        (0x46, &[0xff; 8], Value::Counter64(u64::MAX)),
        (
            0x46,
            &[0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff],
            Value::Counter64(u64::MAX),
        ),
    ] {
        assert_eq!(
            values(&trap_v2c(&[varbind(&oid, tag, content)])),
            [Ok(expected)]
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
    ] {
        assert_eq!(Oid::parse(content).unwrap().to_string(), expected);
    }
}

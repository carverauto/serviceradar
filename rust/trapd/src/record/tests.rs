use crate::build_message;
use crate::decoder::Trap;
use crate::decoder::wire::{COMMUNITY, notification, trap_v1, trap_v2c, varbind, vendor_oid};
use serde_json::{Value, json};

const SNMP_TRAP_OID: &[u8] = &[0x2b, 6, 1, 6, 3, 1, 1, 4, 1, 0];
const IF_DESCR: &[u8] = &[0x2b, 6, 1, 2, 1, 2, 2, 1, 2, 7];
const SNMP_TRAP_COMMUNITY: &[u8] = &[0x2b, 6, 1, 6, 3, 18, 1, 4, 0];

/// The JSON message for a datagram from 192.0.2.1.
fn published(datagram: &[u8]) -> Value {
    let trap = Trap::decode(datagram).unwrap();
    serde_json::to_value(build_message(&trap, "192.0.2.1:50162".parse().unwrap())).unwrap()
}

#[test]
fn a_v1_trap_says_which_trap_it_is_and_keeps_its_header() {
    let message = published(&trap_v1(
        &vendor_oid(&[7]),
        2,
        &[0],
        &[varbind(IF_DESCR, 0x04, b"ethernet7")],
    ));

    assert_eq!(message["source"], "192.0.2.1:50162");
    assert_eq!(message["source_ip"], "192.0.2.1");
    assert_eq!(message["version"], "V1");
    assert_eq!(
        message["body"],
        "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.1: ethernet7"
    );
    assert_eq!(
        message["varbinds"],
        json!([{
            "oid": "1.3.6.1.2.1.2.2.1.2.7",
            "value": "OCTET STRING: ethernet7",
            "type": "OCTET STRING",
        }])
    );
    assert_eq!(
        message["attributes"],
        json!({"snmp": {
            "pdu_type": "trap-v1",
            "trap": {"oid": "1.3.6.1.6.3.1.1.5.3"},
            "uptime": 4242,
            "enterprise": "1.3.6.1.4.1.99999.7",
            "agent_address": "192.0.2.7",
            "generic_trap": 2,
            "specific_trap": 0,
        }})
    );
}

#[test]
fn v2c_traps_and_informs_have_no_v1_header() {
    let varbinds = [varbind(SNMP_TRAP_OID, 0x06, &vendor_oid(&[0, 5]))];
    for (pdu_tag, pdu_type) in [(0xa7, "trap-v2"), (0xa6, "inform")] {
        let message = published(&notification(pdu_tag, &varbinds));
        assert_eq!(message["version"], "V2C");
        assert_eq!(
            message["body"],
            "SNMP trap 1.3.6.1.4.1.99999.0.5 from 192.0.2.1"
        );
        assert_eq!(
            message["attributes"],
            json!({"snmp": {
                "pdu_type": pdu_type,
                "trap": {"oid": "1.3.6.1.4.1.99999.0.5"},
            }})
        );
    }
}

#[test]
fn a_partly_decoded_trap_is_marked_and_holds_no_undecoded_bytes() {
    let good = varbind(IF_DESCR, 0x04, b"ethernet7");
    let bad = varbind(IF_DESCR, 0x40, &[0xde, 0xad, 0xbe, 0xef, 0x99]);
    let bytes_left = bad.len() + 2 * good.len();
    let message = published(&trap_v2c(&[
        good.clone(),
        good.clone(),
        bad,
        good.clone(),
        good,
    ]));

    assert_eq!(message["varbinds"].as_array().unwrap().len(), 2);
    assert_eq!(
        message["attributes"]["snmp"],
        json!({
            "pdu_type": "trap-v2",
            "partial": true,
            "undecoded_varbind": 3,
            "undecoded_bytes": bytes_left,
        })
    );
    assert!(!message.to_string().contains("deadbeef"));
}

#[test]
fn a_published_trap_carries_no_community() {
    // snmpTrapCommunity.0, which a proxy adds to a trap that it forwards.
    let forwarded = varbind(SNMP_TRAP_COMMUNITY, 0x04, COMMUNITY);
    let message = published(&trap_v2c(&[
        forwarded,
        varbind(IF_DESCR, 0x04, b"ethernet7"),
    ]));

    let text = message.to_string();
    let community = std::str::from_utf8(COMMUNITY).unwrap();
    assert!(!text.contains(community), "{text}");
    assert!(!text.contains(&hex::encode(COMMUNITY)), "{text}");
    assert_eq!(
        message["varbinds"],
        json!([{
            "oid": "1.3.6.1.2.1.2.2.1.2.7",
            "value": "OCTET STRING: ethernet7",
            "type": "OCTET STRING",
        }])
    );
    assert_eq!(message["body"], "SNMP trap from 192.0.2.1: ethernet7");
}

#[test]
fn each_type_has_a_readable_value() {
    for (tag, content, name, value) in [
        (0x02, &[42][..], "INTEGER", "INTEGER: 42"),
        (0x05, &[], "NULL", "NULL"),
        (
            0x06,
            &[43, 6, 1],
            "OBJECT IDENTIFIER",
            "OBJECT IDENTIFIER: 1.3.6.1",
        ),
        (0x40, &[192, 0, 2, 3], "IP ADDRESS", "IP ADDRESS: 192.0.2.3"),
        (0x41, &[42], "COUNTER32", "COUNTER32: 42"),
        (0x42, &[42], "UNSIGNED32", "UNSIGNED32: 42"),
        (0x43, &[42], "TIMETICKS", "TIMETICKS: 42"),
        (0x44, &[1, 2], "OPAQUE", "OPAQUE: [1, 2]"),
        (0x46, &[42], "COUNTER64", "COUNTER64: 42"),
        (0x80, &[], "NO SUCH OBJECT", "NO SUCH OBJECT"),
        (0x81, &[], "NO SUCH INSTANCE", "NO SUCH INSTANCE"),
        (0x82, &[], "END OF MIB VIEW", "END OF MIB VIEW"),
    ] {
        let message = published(&trap_v2c(&[varbind(IF_DESCR, tag, content)]));
        let published = &message["varbinds"][0];
        assert_eq!(published["type"], name);
        assert_eq!(published["value"], value);
        assert_eq!(
            published.get("raw"),
            (name == "OPAQUE").then(|| json!("0102")).as_ref()
        );
    }
}

#[test]
fn octet_strings_keep_their_bytes_when_the_text_does_not_show_them() {
    for (octets, shown, raw) in [
        (&b""[..], "", None),
        (b"line one\nline two", "line one\nline two", None),
        ("Z\u{fc}rich".as_bytes(), "Z\u{fc}rich", None),
        (b"Z\xfcrich", "Z\u{fffd}rich", Some("5afc72696368")),
        (b"zero\0", "zero", Some("7a65726f00")),
        (
            b"\x02\x00\x5e\x10\x00\x01",
            "0x02005e100001",
            Some("02005e100001"),
        ),
        (
            b"\x00\x50\x56\x41\x42\x43",
            "0x005056414243",
            Some("005056414243"),
        ),
        (b"\x0a\x41\x42\x01", "0x0a414201", Some("0a414201")),
        (b"\0\0", "0x0000", Some("0000")),
    ] {
        let message = published(&trap_v2c(&[varbind(IF_DESCR, 0x04, octets)]));
        let published = &message["varbinds"][0];
        assert_eq!(published["value"], format!("OCTET STRING: {shown}"));
        assert_eq!(published.get("raw").and_then(Value::as_str), raw);
    }
}

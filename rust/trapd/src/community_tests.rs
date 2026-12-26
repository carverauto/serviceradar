use super::build_message;
use super::value_format_tests::ber;

const COMMUNITY: &str = "example-community";

fn varbind(oid: &[u8], value: &[u8]) -> Vec<u8> {
    let mut body = ber(6, oid);
    body.extend_from_slice(value);
    ber(0x30, &body)
}

/// A synthetic SNMPv2c trap whose message header carries `COMMUNITY`.
fn trap(varbinds: &[Vec<u8>]) -> Vec<u8> {
    let mut pdu = vec![2, 1, 1, 2, 1, 0, 2, 1, 0];
    pdu.extend_from_slice(&ber(0x30, &varbinds.concat()));
    let mut body = vec![2, 1, 1];
    body.extend_from_slice(&ber(4, COMMUNITY.as_bytes()));
    body.extend_from_slice(&ber(0xa7, &pdu));
    ber(0x30, &body)
}

#[test]
fn a_published_trap_carries_no_community() {
    let wire = trap(&[
        // snmpTrapCommunity.0, which a proxy adds to a trap it forwards.
        varbind(
            &[43, 6, 1, 6, 3, 18, 1, 4, 0],
            &ber(4, COMMUNITY.as_bytes()),
        ),
        varbind(&[43, 6, 1, 2, 1, 1, 1, 0], &ber(4, b"synthetic notice")),
    ]);
    let pdu = snmp2::Pdu::from_bytes(&wire).unwrap();
    assert_eq!(pdu.community, COMMUNITY.as_bytes());

    let published =
        serde_json::to_value(build_message(&pdu, "192.0.2.1:162".parse().unwrap())).unwrap();

    assert!(!published.to_string().contains(COMMUNITY), "{published}");
    assert_eq!(
        published["varbinds"],
        serde_json::json!([
            {"oid": "1.3.6.1.2.1.1.1.0", "value": "OCTET STRING: synthetic notice"}
        ])
    );
    assert_eq!(
        published["body"],
        "SNMP trap from 192.0.2.1: synthetic notice"
    );
}

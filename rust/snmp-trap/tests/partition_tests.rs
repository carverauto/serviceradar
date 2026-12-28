use snmp_trap::{
    Block, PartitionTokenError, decode_partition_token, encode_partition_token,
    parse_trap_subject_partition, trap_subject,
};
use std::net::{IpAddr, Ipv4Addr};

#[test]
fn plain_partition_names_stay_readable_and_round_trip() {
    for name in ["default", "site01", "us-west-2", "CampusA", "0"] {
        let token = encode_partition_token(name);
        assert_eq!(token, name);
        assert_eq!(decode_partition_token(&token).unwrap(), name);
    }
}

#[test]
fn special_and_utf8_partition_names_round_trip_to_a_single_safe_token() {
    for name in [
        "site.east",
        "a_b",
        "wild*card>here",
        "space inside",
        "slash/and:colon",
        "café",
        "東京-01",
        "mixed_._*>",
    ] {
        let token = encode_partition_token(name);
        assert!(!token.is_empty());
        assert!(
            token
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'),
            "unsafe token {token:?} for {name:?}"
        );
        assert_eq!(decode_partition_token(&token).unwrap(), name);

        let block = Block::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 10)));
        let subject = trap_subject(name, block);
        assert_eq!(subject.split('.').count(), 5, "subject={subject}");
        assert_eq!(parse_trap_subject_partition(&subject).unwrap(), name);
    }
}

#[test]
fn invalid_tokens_are_rejected() {
    assert_eq!(decode_partition_token(""), Err(PartitionTokenError::Empty));
    assert_eq!(
        decode_partition_token("abc_"),
        Err(PartitionTokenError::TruncatedEscape)
    );
    assert_eq!(
        decode_partition_token("abc_2"),
        Err(PartitionTokenError::TruncatedEscape)
    );
    assert_eq!(
        decode_partition_token("abc_ZZ"),
        Err(PartitionTokenError::InvalidEscape)
    );
    // Uppercase hex and escaped plain ASCII are non-canonical and rejected.
    assert_eq!(
        decode_partition_token("_2E"),
        Err(PartitionTokenError::InvalidEscape)
    );
    assert_eq!(
        decode_partition_token("_61"),
        Err(PartitionTokenError::InvalidEscape)
    );
    assert_eq!(
        decode_partition_token("a.b"),
        Err(PartitionTokenError::InvalidByte(b'.'))
    );
    assert_eq!(
        decode_partition_token("_ff"),
        Err(PartitionTokenError::InvalidUtf8)
    );
}

#[hegel::test]
fn arbitrary_utf8_names_and_source_blocks_round_trip(tc: hegel::TestCase) {
    use hegel::generators as gs;
    use std::borrow::Cow;
    let bytes = tc.draw(gs::binary().min_size(1).max_size(50));
    let name = String::from_utf8_lossy(&bytes);
    let ip = Ipv4Addr::from(tc.draw(gs::integers::<u32>()));
    let subject = trap_subject(&name, Block::of(ip.into()));
    let partition = parse_trap_subject_partition(&subject).unwrap();
    assert_eq!(partition, name);
    assert_eq!(
        matches!(partition, Cow::Borrowed(_)),
        !subject.contains('_')
    );
    assert!(parse_trap_subject_partition(&format!("{subject}.tail")).is_err());
}

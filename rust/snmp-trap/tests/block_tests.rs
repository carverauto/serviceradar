use snmp_trap::Block;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

/// Fixed blocks, computed apart from this crate. A source keeps its order only
/// while its block stays the same.
#[test]
fn the_block_of_an_address_never_changes() {
    for (address, block) in [
        ("192.0.2.1", "b042"),
        ("192.0.2.2", "b077"),
        ("198.51.100.200", "b090"),
        ("2001:db8::1", "b002"),
    ] {
        let address: IpAddr = address.parse().unwrap();
        assert_eq!(Block::of(address).to_string(), block, "{address}");
    }
}

#[test]
fn an_ipv4_address_on_an_ipv6_socket_keeps_its_block() {
    let address = Ipv4Addr::new(198, 51, 100, 200);
    assert_eq!(
        Block::of(address.to_ipv6_mapped().into()),
        Block::of(address.into())
    );
}

#[test]
fn neighbouring_addresses_spread_over_every_block() {
    let mut sources = [0; Block::COUNT];
    for host in 0..=u16::MAX {
        let block = Block::of(Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, host).into());
        let index: usize = block.to_string()[1..].parse().unwrap();
        sources[index] += 1;
    }
    let even = (usize::from(u16::MAX) + 1) / Block::COUNT;
    for (block, &sources) in sources.iter().enumerate() {
        assert!(
            (even / 2..=even * 2).contains(&sources),
            "block {block} has {sources} sources"
        );
    }
}

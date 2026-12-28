//! Synthetic Arancini route shared by correctness, allocation and throughput tests.
use std::net::Ipv4Addr;

pub(super) fn observed_ns() -> i64 {
    chrono::DateTime::parse_from_rfc3339("2026-01-02T03:04:05.123456Z")
        .unwrap()
        .timestamp_nanos_opt()
        .unwrap()
}

pub(crate) fn route(announced: bool) -> Vec<u8> {
    let mapped = |a: [u8; 4]| Ipv4Addr::from(a).to_ipv6_mapped().octets();
    let mut message = capnp::message::Builder::new_default();
    let mut update = message.init_root::<crate::update_capnp::update::Builder>();
    update.set_router_addr(&mapped([192, 0, 2, 1]));
    update.set_peer_addr(&mapped([198, 51, 100, 2]));
    update.set_peer_bgp_id(u32::from(Ipv4Addr::new(192, 0, 2, 3)));
    update.set_router_port(11019);
    update.set_peer_asn(64496);
    update.set_announced(announced);
    update.set_prefix_addr(&mapped([192, 0, 2, 0]));
    update.set_prefix_len(24);
    update.set_time_bmp_header_ns(observed_ns() as u64);
    update.set_time_received_ns(observed_ns() as u64 + 1_000_000_000);
    update.set_next_hop(&mapped([198, 51, 100, 42]));
    update.set_is_post_policy(true);
    update.set_is_adj_rib_out(true);
    update.set_origin("igp");
    update.set_local_preference(150);
    update.set_has_local_preference(true);
    let mut path = update.reborrow().init_as_path(2);
    path.set(0, 64496);
    path.set(1, 64497);
    let mut standard = update.reborrow().init_communities(1).get(0);
    standard.set_asn(64496);
    standard.set_value(23);
    let mut extended = update.reborrow().init_extended_communities(1).get(0);
    extended.set_type_high(1);
    extended.set_type_low(2);
    extended.set_value(&[3, 4, 5, 6, 7, 8]);
    let mut large = update.reborrow().init_large_communities(1).get(0);
    large.set_global_admin(64497);
    large.set_local_data_part1(25);
    large.set_local_data_part2(26);
    capnp::serialize::write_message_to_words(&message)
}

//! Unpacked Arancini Update frames on the route subjects. IPv4 addresses
//! use the same 16-byte mapped representation as the Arancini bridge.

use crate::update_capnp::update;
use anyhow::{Context, Result};
use arancini_lib::update::Update;
use bytes::Bytes;
use capnp::message::{Builder, ScratchSpaceHeapAllocator};
use capnp::{Word, serialize};
use std::net::{IpAddr, Ipv6Addr};

#[cfg(test)]
mod tests;

fn address(ip: IpAddr) -> [u8; 16] {
    match ip {
        IpAddr::V4(v4) => v4.to_ipv6_mapped().octets(),
        IpAddr::V6(v6) => v6.octets(),
    }
}

fn unix_ns(time: chrono::DateTime<chrono::Utc>) -> Result<u64> {
    time.timestamp_nanos_opt()
        .and_then(|ns| u64::try_from(ns).ok())
        .context("BMP timestamp outside the Arancini nanosecond range")
}

pub fn encode(update: &Update) -> Result<Bytes> {
    // Typical routes fit on the stack. Cap'n Proto adds heap segments for
    // larger paths or community lists. Only the framed output escapes.
    let mut scratch = [capnp::word(0, 0, 0, 0, 0, 0, 0, 0); 128];
    let mut message = Builder::new(ScratchSpaceHeapAllocator::new(Word::words_to_bytes_mut(
        &mut scratch,
    )));
    let mut route = message.init_root::<update::Builder>();
    route.set_time_received_ns(unix_ns(update.time_received_ns)?);
    route.set_time_bmp_header_ns(unix_ns(update.time_bmp_header_ns)?);
    route.set_router_addr(&address(update.router_addr));
    route.set_router_port(update.router_port);
    route.set_peer_addr(&address(update.peer_addr));
    route.set_peer_bgp_id(update.peer_bgp_id.into());
    route.set_peer_asn(update.peer_asn);
    route.set_prefix_addr(&address(update.prefix_addr));
    route.set_prefix_len(update.prefix_len);
    route.set_is_post_policy(update.is_post_policy);
    route.set_is_adj_rib_out(update.is_adj_rib_out);
    route.set_announced(update.announced);
    route.set_synthetic(update.synthetic);

    let a = &update.attrs;
    route.set_origin(a.origin.as_str());
    let mut path = route.reborrow().init_as_path(a.as_path.len().try_into()?);
    for (i, &asn) in a.as_path.iter().enumerate() {
        path.set(i as u32, asn);
    }
    route.set_next_hop(&address(
        a.next_hop.unwrap_or(IpAddr::V6(Ipv6Addr::UNSPECIFIED)),
    ));
    route.set_multi_exit_disc(a.multi_exit_discriminator.unwrap_or_default());
    route.set_local_preference(a.local_preference.unwrap_or_default());
    route.set_only_to_customer(a.only_to_customer.unwrap_or_default());
    route.set_atomic_aggregate(a.atomic_aggregate);
    route.set_aggregator_asn(a.aggregator_asn.unwrap_or_default());
    route.set_aggregator_bgp_id(a.aggregator_bgp_id.unwrap_or_default());

    let mut communities = route
        .reborrow()
        .init_communities(a.communities.len().try_into()?);
    for (i, &(asn, value)) in a.communities.iter().enumerate() {
        let mut c = communities.reborrow().get(i as u32);
        c.set_asn(asn);
        c.set_value(value);
    }
    let mut extended = route
        .reborrow()
        .init_extended_communities(a.extended_communities.len().try_into()?);
    for (i, (high, low, value)) in a.extended_communities.iter().enumerate() {
        let mut c = extended.reborrow().get(i as u32);
        c.set_type_high(*high);
        c.set_type_low(*low);
        c.set_value(value);
    }
    let mut large = route
        .reborrow()
        .init_large_communities(a.large_communities.len().try_into()?);
    for (i, &(admin, first, second)) in a.large_communities.iter().enumerate() {
        let mut c = large.reborrow().get(i as u32);
        c.set_global_admin(admin);
        c.set_local_data_part1(first);
        c.set_local_data_part2(second);
    }
    route.set_originator_id(a.originator_id.unwrap_or_default());
    let mut clusters = route
        .reborrow()
        .init_cluster_list(a.cluster_list.len().try_into()?);
    for (i, &id) in a.cluster_list.iter().enumerate() {
        clusters.set(i as u32, id);
    }
    route.set_mp_reach_afi(a.mp_reach_afi.unwrap_or_default());
    route.set_mp_reach_safi(a.mp_reach_safi.unwrap_or_default());
    route.set_mp_unreach_afi(a.mp_unreach_afi.unwrap_or_default());
    route.set_mp_unreach_safi(a.mp_unreach_safi.unwrap_or_default());

    Ok(Bytes::from(serialize::write_message_to_words(&message)))
}

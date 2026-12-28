//! Read a framed Arancini update in place. Attributes stream straight into
//! the shared row metadata buffer without an intermediate JSON document.

use crate::update_capnp::update;
use anyhow::{Context, Result, ensure};
use capnp::{message::ReaderOptions, serialize};
use chrono::{DateTime, Utc};
use serde::ser::{Error as _, Serialize, SerializeStruct, Serializer};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

pub(crate) struct Route {
    pub router: IpAddr,
    pub peer: IpAddr,
    pub asn: u32,
    pub prefix: IpAddr,
    pub prefix_len: u8,
    pub observed_at_us: Option<i64>,
    pub announced: bool,
}

pub(crate) fn decode(mut bytes: &[u8], metadata: &mut Vec<u8>) -> Result<Route> {
    let frame = serialize::read_message_from_flat_slice_no_alloc(&mut bytes, ReaderOptions::new())?;
    ensure!(bytes.is_empty(), "trailing bytes after Arancini frame");
    let update = frame.get_root::<update::Reader>()?;
    let router = ip(update.get_router_addr()?)?;
    let peer = ip(update.get_peer_addr()?)?;
    let prefix_len = update.get_prefix_len();
    // Arancini encodes IPv4 as IPv4-mapped IPv6 with the original 0..32
    // length. A longer prefix in that address range is native IPv6.
    let prefix = match update.get_prefix_addr()? {
        bytes if bytes.len() == 16 && prefix_len > 32 => {
            IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(bytes)?))
        }
        bytes => ip(bytes)?,
    };
    ensure!(
        prefix_len <= if prefix.is_ipv4() { 32 } else { 128 },
        "invalid prefix length"
    );

    let received_ns = update.get_time_received_ns();
    let header_ns = update.get_time_bmp_header_ns();
    let received = timestamp(received_ns)?;
    let bmp_header = timestamp(header_ns)?;
    let observed_at_us = match (header_ns, received_ns) {
        (0, 0) => None,
        (0, _) => Some(received.timestamp_micros()),
        (_, _) => Some(bmp_header.timestamp_micros()),
    };
    let route = Route {
        router,
        peer,
        asn: update.get_peer_asn(),
        prefix,
        prefix_len,
        observed_at_us,
        announced: update.get_announced(),
    };

    metadata.clear();
    let mut serializer = serde_json::Serializer::new(metadata);
    let mut row = serializer.serialize_struct("Route", 17)?;
    row.serialize_field("time_received_ns", &received)?;
    row.serialize_field("time_bmp_header_ns", &bmp_header)?;
    row.serialize_field("router_addr", &route.router)?;
    row.serialize_field("router_port", &update.get_router_port())?;
    row.serialize_field("peer_addr", &route.peer)?;
    row.serialize_field("peer_bgp_id", &Ipv4Addr::from(update.get_peer_bgp_id()))?;
    row.serialize_field("peer_asn", &route.asn)?;
    row.serialize_field("peer_type", &update.get_peer_type())?;
    row.serialize_field("peer_distinguisher", &update.get_peer_distinguisher())?;
    row.serialize_field("prefix_addr", &route.prefix)?;
    row.serialize_field("prefix_len", &route.prefix_len)?;
    row.serialize_field(
        "path_id",
        &update.get_has_path_id().then(|| update.get_path_id()),
    )?;
    row.serialize_field("is_post_policy", &update.get_is_post_policy())?;
    row.serialize_field("is_adj_rib_out", &update.get_is_adj_rib_out())?;
    row.serialize_field("announced", &route.announced)?;
    row.serialize_field("synthetic", &update.get_synthetic())?;
    row.serialize_field("attrs", &Attributes(update))?;
    row.end()?;
    Ok(route)
}

fn timestamp(ns: u64) -> Result<DateTime<Utc>> {
    Ok(DateTime::from_timestamp_nanos(
        ns.try_into().context("BMP timestamp out of range")?,
    ))
}

fn ip(bytes: &[u8]) -> Result<IpAddr> {
    match bytes {
        [a, b, c, d] => Ok(IpAddr::V4(Ipv4Addr::new(*a, *b, *c, *d))),
        _ => {
            let octets: [u8; 16] = bytes.try_into().context("invalid Arancini address")?;
            Ok(IpAddr::V6(Ipv6Addr::from(octets)).to_canonical())
        }
    }
}

// A fresh iterator for the serializer lets even large paths stay in the frame.
struct List<F>(F);

impl<I: Iterator, F: Fn() -> I> Serialize for List<F>
where
    I::Item: Serialize,
{
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq((self.0)())
    }
}

struct Extended<'a>(crate::update_capnp::extended_community::Reader<'a>);

impl Serialize for Extended<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let value = self.0.get_value().map_err(S::Error::custom)?;
        (self.0.get_type_high(), self.0.get_type_low(), value).serialize(serializer)
    }
}

struct Attributes<'a>(update::Reader<'a>);

impl Serialize for Attributes<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let a = self.0;
        let origin = a
            .get_origin()
            .map_err(S::Error::custom)?
            .to_str()
            .map_err(S::Error::custom)?;
        let path = a.get_as_path().map_err(S::Error::custom)?;
        let communities = a.get_communities().map_err(S::Error::custom)?;
        let extended = a.get_extended_communities().map_err(S::Error::custom)?;
        let large = a.get_large_communities().map_err(S::Error::custom)?;
        let clusters = a.get_cluster_list().map_err(S::Error::custom)?;
        let next_hop = match a.get_next_hop().map_err(S::Error::custom)? {
            [] => None,
            bytes => Some(ip(bytes).map_err(S::Error::custom)?),
        };
        let mut attrs = serializer.serialize_struct("Attributes", 18)?;
        attrs.serialize_field("origin", origin)?;
        attrs.serialize_field("as_path", &List(|| path.iter()))?;
        attrs.serialize_field("next_hop", &next_hop)?;
        attrs.serialize_field(
            "multi_exit_discriminator",
            &a.get_has_multi_exit_disc().then(|| a.get_multi_exit_disc()),
        )?;
        attrs.serialize_field(
            "local_preference",
            &a.get_has_local_preference()
                .then(|| a.get_local_preference()),
        )?;
        attrs.serialize_field(
            "only_to_customer",
            &a.get_has_only_to_customer()
                .then(|| a.get_only_to_customer()),
        )?;
        attrs.serialize_field("atomic_aggregate", &a.get_atomic_aggregate())?;
        attrs.serialize_field(
            "aggregator_asn",
            &a.get_has_aggregator_asn().then(|| a.get_aggregator_asn()),
        )?;
        attrs.serialize_field(
            "aggregator_bgp_id",
            &a.get_has_aggregator_bgp_id()
                .then(|| a.get_aggregator_bgp_id()),
        )?;
        attrs.serialize_field(
            "communities",
            &List(|| communities.iter().map(|c| (c.get_asn(), c.get_value()))),
        )?;
        attrs.serialize_field(
            "extended_communities",
            &List(|| extended.iter().map(Extended)),
        )?;
        attrs.serialize_field(
            "large_communities",
            &List(|| {
                large.iter().map(|c| {
                    (
                        c.get_global_admin(),
                        c.get_local_data_part1(),
                        c.get_local_data_part2(),
                    )
                })
            }),
        )?;
        attrs.serialize_field(
            "originator_id",
            &a.get_has_originator_id().then(|| a.get_originator_id()),
        )?;
        attrs.serialize_field("cluster_list", &List(|| clusters.iter()))?;
        attrs.serialize_field(
            "mp_reach_afi",
            &a.get_has_mp_reach_afi().then(|| a.get_mp_reach_afi()),
        )?;
        attrs.serialize_field(
            "mp_reach_safi",
            &a.get_has_mp_reach_safi().then(|| a.get_mp_reach_safi()),
        )?;
        attrs.serialize_field(
            "mp_unreach_afi",
            &a.get_has_mp_unreach_afi().then(|| a.get_mp_unreach_afi()),
        )?;
        attrs.serialize_field(
            "mp_unreach_safi",
            &a.get_has_mp_unreach_safi().then(|| a.get_mp_unreach_safi()),
        )?;
        attrs.end()
    }
}

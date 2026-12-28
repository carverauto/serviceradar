use super::*;
use arancini_lib::update::{Update, UpdateAttributes};
use chrono::Utc;
use hegel::{TestCase, generators as gs};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::Arc;

fn update(
    router_addr: IpAddr,
    peer_addr: IpAddr,
    prefix_addr: IpAddr,
    next_hop: Option<IpAddr>,
) -> Update {
    Update {
        time_received_ns: chrono::DateTime::<Utc>::from_timestamp_nanos(1_750_000_000_123_456_789),
        time_bmp_header_ns: chrono::DateTime::<Utc>::from_timestamp_nanos(
            1_750_000_000_000_000_001,
        ),
        router_addr,
        router_port: 11_019,
        peer_addr,
        peer_bgp_id: Ipv4Addr::new(192, 0, 2, 1),
        peer_asn: 64_512,
        prefix_addr,
        prefix_len: 24,
        is_post_policy: false,
        is_adj_rib_out: false,
        announced: true,
        synthetic: false,
        attrs: Arc::new(UpdateAttributes {
            next_hop,
            ..Default::default()
        }),
    }
}

fn fixture(ipv6: bool) -> Update {
    if ipv6 {
        let ip = |n| IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 1, 0, 0, 0, 0, n));
        let mut event = update(ip(1), ip(2), ip(0), Some(ip(3)));
        event.prefix_len = 64;
        event
    } else {
        update(
            Ipv4Addr::new(192, 0, 2, 1).into(),
            Ipv4Addr::new(198, 51, 100, 2).to_ipv6_mapped().into(),
            Ipv4Addr::new(203, 0, 113, 0).into(),
            Some(Ipv4Addr::new(198, 51, 100, 3).into()),
        )
    }
}

#[hegel::test]
fn frame_preserves_routing_attributes_and_address_families(tc: TestCase) {
    let mut event = fixture(tc.draw(gs::booleans()));
    event.announced = tc.draw(gs::booleans());
    event.synthetic = tc.draw(gs::booleans());
    event.peer_asn = tc.draw(gs::integers::<u32>());
    event.is_adj_rib_out = tc.draw(gs::booleans());
    event.is_post_policy = tc.draw(gs::booleans());
    if tc.draw(gs::booleans()) {
        event.time_bmp_header_ns = chrono::DateTime::<Utc>::from_timestamp_nanos(0);
    }
    let a = Arc::make_mut(&mut event.attrs);
    a.origin = "igp".into();
    a.as_path = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(256));
    a.cluster_list = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(20));
    let tag = tc.draw(gs::integers::<u16>());
    a.communities = vec![(event.peer_asn, tag)];
    a.extended_communities = vec![(1, 2, tc.draw(gs::binary().min_size(6).max_size(6)))];
    a.large_communities = vec![(event.peer_asn, 99, 17)];
    a.atomic_aggregate = tc.draw(gs::booleans());
    if tc.draw(gs::booleans()) {
        a.next_hop = None;
    } else if tc.draw(gs::booleans()) {
        a.next_hop = Some(IpAddr::V6(Ipv6Addr::UNSPECIFIED));
    }
    let draw_u32 = || match tc.draw(gs::integers::<u8>().min_value(0).max_value(2)) {
        0 => None,
        1 => Some(0),
        _ => Some(tc.draw(gs::integers::<u32>())),
    };
    let draw_u16 = || match tc.draw(gs::integers::<u8>().min_value(0).max_value(2)) {
        0 => None,
        1 => Some(0),
        _ => Some(tc.draw(gs::integers::<u16>())),
    };
    let draw_u8 = || match tc.draw(gs::integers::<u8>().min_value(0).max_value(2)) {
        0 => None,
        1 => Some(0),
        _ => Some(tc.draw(gs::integers::<u8>())),
    };
    a.multi_exit_discriminator = draw_u32();
    a.local_preference = draw_u32();
    a.only_to_customer = draw_u32();
    a.aggregator_asn = draw_u32();
    a.aggregator_bgp_id = draw_u32();
    a.originator_id = draw_u32();
    a.mp_reach_afi = draw_u16();
    a.mp_reach_safi = draw_u8();
    a.mp_unreach_afi = draw_u16();
    a.mp_unreach_safi = draw_u8();

    let path_id = draw_u32();
    let route = RouteUpdate {
        update: event.clone(),
        path_id,
    };

    let bytes = encode(&route).unwrap();
    let mut remaining = bytes.as_ref();
    let reader =
        capnp::serialize::read_message_from_flat_slice(&mut remaining, Default::default()).unwrap();
    let r = reader.get_root::<update::Reader>().unwrap();
    assert!(remaining.is_empty());
    let debug_text = format!("{r:?}");
    assert!(debug_text.contains("pathId = "));
    assert!(debug_text.contains("hasPathId = "));
    assert_eq!(r.get_has_path_id().then(|| r.get_path_id()), route.path_id);
    assert_eq!(r.get_time_received_ns(), 1_750_000_000_123_456_789);
    assert_eq!(
        r.get_time_bmp_header_ns(),
        event.time_bmp_header_ns.timestamp_nanos_opt().unwrap() as u64
    );
    assert_eq!(r.get_peer_asn(), event.peer_asn);
    assert_eq!(r.get_is_adj_rib_out(), event.is_adj_rib_out);
    assert_eq!(r.get_is_post_policy(), event.is_post_policy);
    assert_eq!(r.get_announced(), event.announced);
    assert_eq!(r.get_synthetic(), event.synthetic);
    assert_eq!(r.get_atomic_aggregate(), event.attrs.atomic_aggregate);
    let read_ip = |bytes: &[u8]| {
        IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(bytes).unwrap())).to_canonical()
    };
    assert_eq!(
        read_ip(r.get_router_addr().unwrap()),
        event.router_addr.to_canonical()
    );
    assert_eq!(
        read_ip(r.get_peer_addr().unwrap()),
        event.peer_addr.to_canonical()
    );
    assert_eq!(
        read_ip(r.get_prefix_addr().unwrap()),
        event.prefix_addr.to_canonical()
    );
    assert_eq!(r.get_prefix_len(), event.prefix_len);
    let decoded_next_hop = match r.get_next_hop().unwrap() {
        [] => None,
        bytes => Some(read_ip(bytes)),
    };
    assert_eq!(
        decoded_next_hop,
        event.attrs.next_hop.map(|ip| ip.to_canonical())
    );
    assert_eq!(
        r.get_has_multi_exit_disc().then(|| r.get_multi_exit_disc()),
        event.attrs.multi_exit_discriminator
    );
    assert_eq!(
        r.get_has_local_preference()
            .then(|| r.get_local_preference()),
        event.attrs.local_preference
    );
    assert_eq!(
        r.get_has_only_to_customer()
            .then(|| r.get_only_to_customer()),
        event.attrs.only_to_customer
    );
    assert_eq!(
        r.get_has_aggregator_asn().then(|| r.get_aggregator_asn()),
        event.attrs.aggregator_asn
    );
    assert_eq!(
        r.get_has_aggregator_bgp_id()
            .then(|| r.get_aggregator_bgp_id()),
        event.attrs.aggregator_bgp_id
    );
    assert_eq!(
        r.get_has_originator_id().then(|| r.get_originator_id()),
        event.attrs.originator_id
    );
    assert_eq!(
        r.get_has_mp_reach_afi().then(|| r.get_mp_reach_afi()),
        event.attrs.mp_reach_afi
    );
    assert_eq!(
        r.get_has_mp_reach_safi().then(|| r.get_mp_reach_safi()),
        event.attrs.mp_reach_safi
    );
    assert_eq!(
        r.get_has_mp_unreach_afi().then(|| r.get_mp_unreach_afi()),
        event.attrs.mp_unreach_afi
    );
    assert_eq!(
        r.get_has_mp_unreach_safi().then(|| r.get_mp_unreach_safi()),
        event.attrs.mp_unreach_safi
    );
    assert!(
        r.get_as_path()
            .unwrap()
            .iter()
            .eq(event.attrs.as_path.iter().copied())
    );
    assert!(
        r.get_cluster_list()
            .unwrap()
            .iter()
            .eq(event.attrs.cluster_list.iter().copied())
    );
    let standard = r.get_communities().unwrap().get(0);
    assert_eq!(
        (standard.get_asn(), standard.get_value()),
        (event.peer_asn, tag)
    );
    let ext = r.get_extended_communities().unwrap().get(0);
    assert_eq!(
        ext.get_value().unwrap(),
        event.attrs.extended_communities[0].2
    );
    let large = r.get_large_communities().unwrap().get(0);
    assert_eq!(
        (
            large.get_global_admin(),
            large.get_local_data_part1(),
            large.get_local_data_part2()
        ),
        (event.peer_asn, 99, 17)
    );
}

#[test]
fn oversized_path_uses_extra_segments_and_bad_timestamps_do_not_wrap() {
    let mut event = fixture(true);
    Arc::make_mut(&mut event.attrs).as_path = vec![64496; 1024];
    let bytes = encode(&RouteUpdate {
        update: event.clone(),
        path_id: Some(0xf000_0001),
    })
    .unwrap();
    let reader =
        capnp::serialize::read_message_from_flat_slice(&mut bytes.as_ref(), Default::default())
            .unwrap();
    let root = reader.get_root::<update::Reader>().unwrap();
    assert_eq!(root.get_has_path_id().then(|| root.get_path_id()), Some(0xf000_0001));
    let path = root.get_as_path().unwrap();
    assert_eq!(path.len(), 1024);
    assert_eq!(path.get(1023), 64496);
    event.time_received_ns = chrono::DateTime::from_timestamp_nanos(-1);
    assert!(
        encode(&RouteUpdate {
            update: event,
            path_id: None,
        })
        .is_err()
    );
}

#[test]
#[ignore = "run with //rust/bmp-collector:bmp_encoding_bench"]
fn bench_bmp_encoding() {
    use criterion::Criterion;
    use std::hint::black_box;
    use std::time::Duration;
    let mut criterion = Criterion::default()
        .warm_up_time(Duration::from_millis(500))
        .measurement_time(Duration::from_secs(1))
        .sample_size(20);
    if let Ok(tmp) = std::env::var("TEST_TMPDIR") {
        criterion = criterion.output_directory(&std::path::Path::new(&tmp).join("criterion"));
    }
    for size in [4, 64, 512] {
        let mut event = fixture(false);
        let attrs = Arc::make_mut(&mut event.attrs);
        attrs.as_path = vec![64496; size];
        attrs.communities = vec![(64496, 18); 4];
        attrs.large_communities = vec![(64496, 1, 2); 2];
        let route = RouteUpdate {
            update: event,
            path_id: None,
        };
        let payload = encode(&route).unwrap();
        println!("path={size} frame_bytes={}", payload.len());
        criterion.bench_function(&format!("bmp/encode/{size}"), |b| {
            b.iter(|| encode(black_box(&route)).unwrap())
        });
        criterion.bench_function(&format!("bmp/retry/{size}"), |b| {
            b.iter(|| black_box(&payload).clone())
        });
    }
}

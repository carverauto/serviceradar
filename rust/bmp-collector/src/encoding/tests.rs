use super::*;
use arancini_lib::update::UpdateAttributes;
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
    let a = Arc::make_mut(&mut event.attrs);
    a.origin = "igp".into();
    a.as_path = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(256));
    a.cluster_list = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(20));
    let tag = tc.draw(gs::integers::<u16>());
    a.communities = vec![(event.peer_asn, tag)];
    a.extended_communities = vec![(1, 2, tc.draw(gs::binary().min_size(6).max_size(6)))];
    a.large_communities = vec![(event.peer_asn, 99, 17)];
    if tc.draw(gs::booleans()) {
        a.next_hop = None;
    }

    let bytes = encode(&event).unwrap();
    let mut remaining = bytes.as_ref();
    let reader =
        capnp::serialize::read_message_from_flat_slice(&mut remaining, Default::default()).unwrap();
    let r = reader.get_root::<update::Reader>().unwrap();
    assert!(remaining.is_empty());
    assert_eq!(r.get_time_received_ns(), 1_750_000_000_123_456_789);
    assert_eq!(r.get_time_bmp_header_ns(), 1_750_000_000_000_000_001);
    assert_eq!(r.get_peer_asn(), event.peer_asn);
    assert_eq!(r.get_is_adj_rib_out(), event.is_adj_rib_out);
    assert_eq!(r.get_is_post_policy(), event.is_post_policy);
    assert_eq!(r.get_announced(), event.announced);
    assert_eq!(r.get_synthetic(), event.synthetic);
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
    assert_eq!(
        read_ip(r.get_next_hop().unwrap()),
        event
            .attrs
            .next_hop
            .unwrap_or(IpAddr::V6(Ipv6Addr::UNSPECIFIED))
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
    let bytes = encode(&event).unwrap();
    let reader =
        capnp::serialize::read_message_from_flat_slice(&mut bytes.as_ref(), Default::default())
            .unwrap();
    let path = reader
        .get_root::<update::Reader>()
        .unwrap()
        .get_as_path()
        .unwrap();
    assert_eq!(path.len(), 1024);
    assert_eq!(path.get(1023), 64496);
    event.time_received_ns = chrono::DateTime::from_timestamp_nanos(-1);
    assert!(encode(&event).is_err());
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
        let payload = encode(&event).unwrap();
        println!("path={size} frame_bytes={}", payload.len());
        criterion.bench_function(&format!("bmp/encode/{size}"), |b| {
            b.iter(|| encode(black_box(&event)).unwrap())
        });
        criterion.bench_function(&format!("bmp/retry/{size}"), |b| {
            b.iter(|| black_box(&payload).clone())
        });
    }
}

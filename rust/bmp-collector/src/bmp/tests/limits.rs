use super::*;

#[tokio::test]
async fn rejects_combined_nlri_before_sending_and_preserves_valid_controls() {
    let socket = "192.0.2.1:11019".parse().unwrap();
    let prefix = [24, 192, 0, 2];
    let (tx, mut rx_all) = test_sink(8193);
    let rx = &mut rx_all.updates;
    let mut session = Session::new();
    let mut exact = route_frame(&prefix.repeat(8192), &[], &[]);
    session
        .process(tx.clone(), socket, "conn-test", &mut exact)
        .await
        .unwrap();
    for _ in 0..8192 {
        let route = rx.try_recv().unwrap();
        assert_eq!(route.path_id, None);
        assert!(route.announced);
        assert_eq!(route.prefix_len, 24);
        assert_eq!(
            route.prefix_addr,
            "::ffff:192.0.2.0".parse::<std::net::IpAddr>().unwrap()
        );
    }
    assert!(rx.try_recv().is_err());
    let mut path_prefixes = Vec::new();
    for ordinal in 0..8193u32 {
        let id = ordinal | 0xf000_0000;
        path_prefixes.extend_from_slice(&id.to_be_bytes());
        path_prefixes.push(0); // Synthetic default route with Add-Path.
    }
    let mut duplicate_mp = mp_attribute(14, 4096);
    duplicate_mp.extend_from_slice(&mp_attribute(15, 4097));
    let mut repeated = route_frame(
        &[],
        &[],
        &[mp_attribute(14, 4096), mp_attribute(14, 4097)].concat(),
    );
    let error = session
        .process(tx.clone(), socket, "conn-test", &mut repeated)
        .await
        .unwrap_err();
    assert!(
        format!("{error:#}").contains("invalid MP NLRI carrier"),
        "{error:#}"
    );
    assert!(rx.try_recv().is_err());
    let plain = [
        route_frame(&prefix.repeat(8193), &[], &[]),
        route_frame(&prefix.repeat(4096), &prefix.repeat(4097), &[]),
        route_frame(&[], &[], &duplicate_mp),
    ];
    let with_id = [
        route_frame(&path_prefixes, &[], &[]),
        route_frame(&[], &[], &mp_attribute_with_nlri(0x90, 14, &path_prefixes)),
        route_frame(&[], &[], &mp_attribute_with_nlri(0x90, 15, &path_prefixes)),
    ];
    let mut add_path_session = Session::new();
    decode_bmp_message(&mut add_path_session.decoder, &mut add_path_peer_up()).unwrap();
    for (decoder, frames) in [(&mut session, plain), (&mut add_path_session, with_id)] {
        for mut frame in frames {
            let error = decoder
                .process(tx.clone(), socket, "conn-test", &mut frame)
                .await
                .unwrap_err();
            assert!(
                error.to_string().contains("prefix count"),
                "wrong rejection: {error:#}"
            );
            assert!(
                rx.try_recv().is_err(),
                "oversized message partially published"
            );
        }
    }
    // An UPDATE may replace an existing route. A matching withdrawal must
    // leave the new announcement in place for both classic and MP NLRI.
    let mut overlap = mp_attribute(14, 1);
    overlap.extend_from_slice(&mp_attribute(15, 1));
    let mut replacement = route_frame(&prefix, &prefix, &overlap);
    session
        .process(tx.clone(), socket, "conn-test", &mut replacement)
        .await
        .unwrap();
    let v4 = "::ffff:192.0.2.0";
    let v6 = "2001:db8::";
    assert_update(rx, v4, 24, true);
    assert_update(rx, v6, 32, true);
    assert!(rx.try_recv().is_err());

    // With distinct prefixes the same four carriers must all be delivered.
    let mut distinct = mp_attribute_with_nlri(0x90, 14, &[48, 0x20, 1, 0xd, 0xb8, 0, 1]);
    distinct.extend_from_slice(&mp_attribute(15, 1));
    let mut valid = route_frame(&[24, 198, 51, 100], &prefix, &distinct);
    session
        .process(tx, socket, "conn-test", &mut valid)
        .await
        .unwrap();
    assert_update(rx, "::ffff:198.51.100.0", 24, true);
    assert_update(rx, v4, 24, false);
    assert_update(rx, "2001:db8:1::", 48, true);
    assert_update(rx, v6, 32, false);
    assert!(rx.try_recv().is_err());
}

fn assert_update(
    rx: &mut tokio::sync::mpsc::Receiver<Update>,
    address: &str,
    len: u8,
    announced: bool,
) {
    let route = rx.try_recv().unwrap();
    assert_eq!(
        route.prefix_addr,
        address.parse::<std::net::IpAddr>().unwrap()
    );
    assert_eq!(route.prefix_len, len);
    assert_eq!(route.announced, announced);
    assert!(!route.synthetic);
}

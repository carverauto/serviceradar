use super::*;

#[test]
fn hex_partition_with_ipv6_peer_preserves_source_ip_across_all_rule_paths() {
    let base_cfg = Config::from_string("[output]\npartition = \"a\"\n").unwrap();
    let extra_cfg =
        Config::from_string("[output]\npartition = \"a\"\n[output.fields]\nsite = \"SITE01\"\n")
            .unwrap();
    let passthrough = json!({
        "nodes": [
            {"id": "in", "type": "inputNode", "name": "Request"},
            {"id": "out", "type": "outputNode", "name": "Response"}
        ],
        "edges": [
            {"id": "e1", "sourceId": "in", "targetId": "out", "type": "edge"}
        ]
    })
    .to_string();
    let sample = Record {
        remote_addr: Some("2001:db8::7".to_owned()),
        ..record()
    };

    for (cfg, rules) in [
        (
            &base_cfg,
            Arc::new(ActiveRules::new("events", "logs.syslog")),
        ),
        (&base_cfg, active(&[])),
        (
            &base_cfg,
            active(&[("pass".to_owned(), passthrough.clone())]),
        ),
        (
            &extra_cfg,
            Arc::new(ActiveRules::new("events", "logs.syslog")),
        ),
        (&extra_cfg, active(&[("pass".to_owned(), passthrough)])),
    ] {
        let (_, request) = decode(&encoder(cfg, rules).encode(props::copy(&sample)).unwrap());
        let log = only_record(&request);
        assert_eq!(
            attribute(log, "serviceradar.column.source_ip"),
            Some(&otlp::any_value::Value::String("2001:db8::7".to_owned()))
        );
        assert_eq!(
            attribute(log, "_remote_addr"),
            Some(&otlp::any_value::Value::String("a:2001:db8::7".to_owned()))
        );
    }
}

#[hegel::test]
fn direct_mapping_matches_rule_fields_including_transport_provenance(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let config = Config::from_string("[output]\npartition = \"a\"\n").unwrap();
    let encoder = encoder(&config, active(&[]));
    let mut sample = props::any_record(&tc);
    const ADDRS: &[Option<&str>] = &[
        None,
        Some("192.0.2.21:514"),
        Some("2001:db8::7"),
        Some("[2001:db8::7]:514"),
        Some("::ffff:192.0.2.41"),
        Some("::1"),
        Some("unknown"),
    ];
    sample.remote_addr = tc.draw(gs::sampled_from(ADDRS)).map(str::to_owned);
    sample.sd.get_or_insert_with(Vec::new).push(StructuredData {
        sd_id: None,
        pairs: vec![
            (
                "_syslog_format".to_owned(),
                SDValue::String("rfc3164".to_owned()),
            ),
            (
                "_syslog_parse_fallback".to_owned(),
                SDValue::Bool(tc.draw(gs::booleans())),
            ),
            (
                "_remote_addr".to_owned(),
                SDValue::String("192.0.2.99".to_owned()),
            ),
        ],
    });
    let input = encoder.rule_input(&sample).to_value();
    let received = 1_760_000_000_123_456_000;
    let expected = row::resource_logs(
        input.as_object().unwrap(),
        encoder.transport_addr(&sample),
        received,
    );
    let direct = row::unruled(sample, "a", received);
    assert_eq!(direct, expected);
}

#[hegel::test]
fn props_udp_peer_wins_over_structured_data_and_extra_fields(tc: hegel::TestCase) {
    use crate::flowgger::input::udp_input::handle_record_maybe_compressed;
    use hegel::generators as gs;
    use std::sync::mpsc::sync_channel;

    let octet = tc.draw(gs::integers::<u8>().min_value(1).max_value(254));
    let peer: std::net::SocketAddr = if tc.draw(gs::booleans()) {
        format!("[2001:db8::{octet:x}]:514").parse().unwrap()
    } else {
        format!("192.0.2.{octet}:514").parse().unwrap()
    };
    let line = br#"<13>1 2030-01-02T03:04:05Z relay.example.com app - - [meta@1 remote_addr="198.51.100.1" detail="synthetic"] message"#;
    let cfg = Config::from_string(
        "[output]\npartition = 'lab'\n[output.fields]\n_remote_addr = '198.51.100.2'\n",
    )
    .unwrap();
    // Map the ordinary field through a real rule so a dropped record or
    // ignored structured data cannot satisfy the source address check.
    let rules = active(&[(
        "detail".to_owned(),
        sets(&[("attributes.detail", "_detail")]),
    )]);
    let (tx, rx) = sync_channel(1);
    handle_record_maybe_compressed(
        line,
        peer,
        &tx,
        &AutoDecoder::new(&cfg),
        &encoder(&cfg, rules),
    )
    .unwrap();
    let (_, request) = decode(&rx.try_recv().unwrap());
    let log = only_record(&request);
    for (key, expected) in [
        ("serviceradar.column.source_ip", peer.ip().to_string()),
        ("_remote_addr", format!("lab:{}", peer.ip())),
        ("detail", "synthetic".to_owned()),
    ] {
        assert_eq!(
            attribute(log, key),
            Some(&otlp::any_value::Value::String(expected)),
            "{key}"
        );
    }
}

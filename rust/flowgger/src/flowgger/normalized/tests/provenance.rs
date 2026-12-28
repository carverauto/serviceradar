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

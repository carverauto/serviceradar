// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Rejection boundary tests for gNMI `serviceradar.metric.v1` batches.

use super::gnmi::{
    MetricSpec, PointSpec, TEST_OBS_NS, VALID_SUBJECT, encode_batch, encode_point,
    encode_raw_batch, run_gnmi, valid_identity, valid_mtu_metric, valid_resource,
};
use super::*;

fn assert_rejected(subject: &str, payload: &[u8], label: &str) {
    let mut sinks = ndjson_sinks();
    let out = run_gnmi(subject, payload, "", "", &mut sinks);
    assert!(
        matches!(out, TransformOutcome::DeadLetter { .. }),
        "{label}: {out:?}"
    );
    assert_eq!(rows(&sinks, TableId::TimeseriesMetrics).len(), 0, "{label}");
}

fn mtu_with_point_edit(f: impl FnOnce(&mut Vec<u8>)) -> Vec<u8> {
    let mut pt = encode_point(&PointSpec::valid("port/1", 1500), "1500");
    f(&mut pt);
    let mut m = Vec::new();
    pb::str(1, "gnmi.interface.mtu", &mut m);
    pb::str(2, "gnmi", &mut m);
    pb::uint(3, 1, &mut m);
    pb::str(6, "By", &mut m);
    pb::bytes(20, &pt, &mut m);
    m
}

fn wrap_metric(m: MetricSpec<'_>) -> Vec<u8> {
    encode_batch("rack.a", "reader+1", "device/7", "", "", "gnmi", &[m])
}

#[test]
fn rejects_spoofed_subject_wrong_block_and_identity_conflicts() {
    let mtu = [MetricSpec::mtu("port/1", 1500)];
    let valid = encode_batch("rack.a", "reader+1", "device/7", "", "", "gnmi", &mtu);
    for (subject, label) in [
        ("metrics.snmp", "alternate subject claiming gnmi"),
        ("metrics.gnmi.rack.a.reader.device", "unversioned gnmi root"),
        (
            "metrics.v1.b023.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc",
            "wrong block",
        ),
        (
            "metrics.v1.b128.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc",
            "block >= 128",
        ),
        (
            "metrics.v1.b022.gnmi.cmFjay5h=.cmVhZGVyKzE.ZGV2aWNlLzc",
            "padded b64url",
        ),
        (
            "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc.x",
            "extra token",
        ),
    ] {
        assert_rejected(subject, &valid, label);
    }

    for (p, c, d, a, g, s, label) in [
        (
            "other",
            "reader+1",
            "device/7",
            "",
            "",
            "gnmi",
            "partition mismatch",
        ),
        (
            "rack.a",
            "other",
            "device/7",
            "",
            "",
            "gnmi",
            "collector mismatch",
        ),
        (
            "rack.a",
            "reader+1",
            "device/8",
            "",
            "",
            "gnmi",
            "device mismatch",
        ),
        (
            "rack.a",
            "reader+1",
            "device/7",
            "agent-1",
            "",
            "gnmi",
            "nonempty agent_id",
        ),
        (
            "rack.a",
            "reader+1",
            "device/7",
            "",
            "gw-1",
            "gnmi",
            "nonempty gateway_id",
        ),
        (
            "rack.a",
            "reader+1",
            "device/7",
            "",
            "",
            "snmp-metrics",
            "wrong source",
        ),
    ] {
        let payload = encode_batch(p, c, d, a, g, s, &mtu);
        assert_rejected(VALID_SUBJECT, &payload, label);
    }
}

#[test]
fn rejects_invalid_interface_reserved_keys_and_profile_violations() {
    let bad_pt = |f: fn(&mut PointSpec<'_>)| {
        let mut pt = PointSpec::valid("port/1", 1500);
        f(&mut pt);
        let mut m = MetricSpec::mtu("port/1", 1500);
        m.points = vec![encode_point(&pt, "1500")];
        wrap_metric(m)
    };
    let mut bad_unit = MetricSpec::mtu("port/1", 1500);
    bad_unit.unit = "bytes";
    let mut bad_kind = MetricSpec::counter("gnmi.interface.in_octets", "port/1", 10);
    bad_kind.kind = 1;
    let mut bad_mtu_mono = MetricSpec::mtu("port/1", 1500);
    bad_mtu_mono.monotonic = true;
    let mut reserved_tag = MetricSpec::mtu("port/1", 1500);
    reserved_tag.tags.push(("source", "spoof"));
    let mut reserved_meta = MetricSpec::mtu("port/1", 1500);
    reserved_meta.meta.push(("raw_value", "999"));
    let mut metric_if_tag = MetricSpec::mtu("port/1", 1500);
    metric_if_tag.tags.push(("interface", "port/2"));
    let mut metric_if_meta = MetricSpec::mtu("port/1", 1500);
    metric_if_meta.meta.push(("interface", "port/2"));

    for (payload, label) in [
        (
            wrap_metric(MetricSpec::mtu(" port/1", 1500)),
            "leading space interface",
        ),
        (wrap_metric(MetricSpec::mtu("", 1500)), "empty interface"),
        (
            wrap_metric(MetricSpec::mtu("*", 1500)),
            "wildcard interface",
        ),
        (
            wrap_metric(MetricSpec::mtu("port/1", u64::from(u16::MAX) + 1)),
            "mtu overflow",
        ),
        (
            wrap_metric(MetricSpec::counter("gnmi.interface.unknown", "port/1", 1)),
            "unknown metric",
        ),
        (wrap_metric(bad_unit), "wrong unit"),
        (wrap_metric(bad_kind), "wrong kind"),
        (wrap_metric(bad_mtu_mono), "monotonic mtu"),
        (wrap_metric(reserved_tag), "reserved tag"),
        (wrap_metric(reserved_meta), "reserved metadata"),
        (wrap_metric(metric_if_tag), "interface in metric tags"),
        (wrap_metric(metric_if_meta), "interface in metric metadata"),
        (bad_pt(|p| p.attrs.clear()), "missing interface"),
        (
            bad_pt(|p| p.attrs.push(("interface", "port/2"))),
            "duplicate interface",
        ),
        (bad_pt(|p| p.raw_type = 1), "wrong raw_value_type"),
        (bad_pt(|p| p.observed_ns = 0), "zero timestamp"),
        (bad_pt(|p| p.if_index = 7), "nonzero if_index"),
        (bad_pt(|p| p.raw_value = "01500"), "non-canonical raw_value"),
        (
            encode_batch(
                "rack.a",
                "reader+1",
                "device/7",
                "",
                "",
                "gnmi",
                &[
                    MetricSpec::counter("gnmi.interface.in_octets", "port/1", 100),
                    MetricSpec::mtu(" port/1", 1500),
                ],
            ),
            "partial invalid batch writes zero rows",
        ),
    ] {
        assert_rejected(VALID_SUBJECT, &payload, label);
    }
}

#[test]
fn rejects_duplicate_fields() {
    let mut dup_device = valid_resource();
    pb::str(9, "device/7", &mut dup_device);
    let mut dup_partition = valid_resource();
    pb::str(3, "rack.a", &mut dup_partition);
    let mut dup_empty_agent = valid_resource();
    pb::str(1, "", &mut dup_empty_agent);
    pb::str(1, "", &mut dup_empty_agent);
    let mut dup_identity = valid_identity();
    pb::str(1, "gnmi", &mut dup_identity);
    let mut dup_metric_name = valid_mtu_metric();
    pb::str(1, "gnmi.interface.mtu", &mut dup_metric_name);

    let mut bad_id_wt = valid_identity();
    pb::uint(5, 0, &mut bad_id_wt);
    for (res, id, m, label) in [
        (
            valid_resource(),
            bad_id_wt,
            valid_mtu_metric(),
            "wrong wire type identity tag 5",
        ),
        (
            dup_device,
            valid_identity(),
            valid_mtu_metric(),
            "duplicate resource device_id",
        ),
        (
            dup_partition,
            valid_identity(),
            valid_mtu_metric(),
            "duplicate resource partition",
        ),
        (
            dup_empty_agent,
            valid_identity(),
            valid_mtu_metric(),
            "duplicate empty agent_id",
        ),
        (
            valid_resource(),
            dup_identity,
            valid_mtu_metric(),
            "duplicate identity source",
        ),
        (
            valid_resource(),
            valid_identity(),
            dup_metric_name,
            "duplicate metric name",
        ),
        (
            valid_resource(),
            valid_identity(),
            mtu_with_point_edit(|pt| pb::str(2, "1500", pt)),
            "duplicate point raw_value",
        ),
        (
            valid_resource(),
            valid_identity(),
            mtu_with_point_edit(|pt| pb::uint(4, TEST_OBS_NS, pt)),
            "duplicate point observed_at",
        ),
        (
            valid_resource(),
            valid_identity(),
            mtu_with_point_edit(|pt| {
                pb::uint(7, 0, pt);
                pb::uint(7, 0, pt);
            }),
            "duplicate point if_index",
        ),
    ] {
        assert_rejected(VALID_SUBJECT, &encode_raw_batch(&res, &id, &m), label);
    }
}

#[test]
fn rejects_disallowed_point_and_resource_fields() {
    for (label, edit) in [
        (
            "point start_time_unix_nano nonzero",
            Box::new(|pt: &mut Vec<u8>| pb::uint(5, 1, pt)) as Box<dyn FnOnce(&mut Vec<u8>)>,
        ),
        (
            "point start_time_unix_nano duplicate zero",
            Box::new(|pt: &mut Vec<u8>| {
                pb::uint(5, 0, pt);
                pb::uint(5, 0, pt);
            }),
        ),
        (
            "point start_time_unix_nano wrong wire type",
            Box::new(|pt: &mut Vec<u8>| pb::str(5, "", pt)),
        ),
        (
            "point reset_anchor nonempty",
            Box::new(|pt: &mut Vec<u8>| pb::str(6, "r1", pt)),
        ),
        (
            "point reset_anchor duplicate empty",
            Box::new(|pt: &mut Vec<u8>| {
                pb::str(6, "", pt);
                pb::str(6, "", pt);
            }),
        ),
        (
            "point reset_anchor wrong wire type",
            Box::new(|pt: &mut Vec<u8>| pb::uint(6, 0, pt)),
        ),
        (
            "point interface_uid nonempty",
            Box::new(|pt: &mut Vec<u8>| pb::str(8, "if-uid-1", pt)),
        ),
        (
            "point interface_uid duplicate empty",
            Box::new(|pt: &mut Vec<u8>| {
                pb::str(8, "", pt);
                pb::str(8, "", pt);
            }),
        ),
        (
            "point interface_uid wrong wire type",
            Box::new(|pt: &mut Vec<u8>| pb::uint(8, 0, pt)),
        ),
        (
            "point series_identity_hint nonempty",
            Box::new(|pt: &mut Vec<u8>| pb::str(9, "hint-1", pt)),
        ),
        (
            "point series_identity_hint duplicate empty",
            Box::new(|pt: &mut Vec<u8>| {
                pb::str(9, "", pt);
                pb::str(9, "", pt);
            }),
        ),
        (
            "point series_identity_hint wrong wire type",
            Box::new(|pt: &mut Vec<u8>| pb::uint(9, 0, pt)),
        ),
    ] {
        let payload = encode_raw_batch(
            &valid_resource(),
            &valid_identity(),
            &mtu_with_point_edit(edit),
        );
        assert_rejected(VALID_SUBJECT, &payload, label);
    }

    for (tag, name) in [(4, "service_name"), (5, "service_type")] {
        let mut res = valid_resource();
        pb::str(tag, "spoof", &mut res);
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&res, &valid_identity(), &valid_mtu_metric()),
            name,
        );

        let mut dup = valid_resource();
        pb::str(tag, "", &mut dup);
        pb::str(tag, "", &mut dup);
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&dup, &valid_identity(), &valid_mtu_metric()),
            &format!("duplicate empty {name}"),
        );

        let mut bad_wt = valid_resource();
        pb::uint(tag, 0, &mut bad_wt);
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&bad_wt, &valid_identity(), &valid_mtu_metric()),
            &format!("wrong wire type {name}"),
        );
    }
}

#[test]
fn rejects_boundary_override_and_suppression_reserved_keys() {
    for (key, val) in [
        ("host", "192.0.2.10"),
        ("target", "192.0.2.20"),
        ("host_id", "host-spoof"),
        ("interface_uid", "if-spoof"),
        ("non_numeric", "true"),
        ("series_identity_hint", "hint-spoof"),
    ] {
        let mut pt_attr = PointSpec::valid("port/1", 1500);
        pt_attr.attrs.push((key, val));
        let mut m_attr = MetricSpec::mtu("port/1", 1500);
        m_attr.points = vec![encode_point(&pt_attr, "1500")];
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_attr),
            &format!("point attr {key}"),
        );

        let mut pt_meta = PointSpec::valid("port/1", 1500);
        pt_meta.meta.push((key, val));
        let mut m_pmeta = MetricSpec::mtu("port/1", 1500);
        m_pmeta.points = vec![encode_point(&pt_meta, "1500")];
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_pmeta),
            &format!("point meta {key}"),
        );

        let mut m_tag = MetricSpec::mtu("port/1", 1500);
        m_tag.tags.push((key, val));
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_tag),
            &format!("metric tag {key}"),
        );

        let mut m_meta = MetricSpec::mtu("port/1", 1500);
        m_meta.meta.push((key, val));
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_meta),
            &format!("metric meta {key}"),
        );
    }
}

#[test]
fn rejects_ai_fabric_and_optics_unit_value_and_attribute_violations() {
    for (metric, label) in [
        (
            MetricSpec::double_gauge(
                "gnmi.transceiver.tx_power",
                "mW",
                vec![("component", "Ethernet1/1")],
                1.0,
                "1.0",
            ),
            "wrong UCUM unit for tx_power",
        ),
        (
            MetricSpec::double_gauge(
                "gnmi.transceiver.temperature",
                "C",
                vec![("component", "Ethernet1/1")],
                42.0,
                "42.0",
            ),
            "wrong UCUM unit for temperature",
        ),
        (
            MetricSpec::double_gauge(
                "gnmi.transceiver.pre_fec_ber",
                "1",
                vec![("component", "Ethernet1/1")],
                -0.001,
                "-0.001",
            ),
            "negative pre_fec_ber",
        ),
        (
            MetricSpec::double_gauge(
                "gnmi.transceiver.rx_power",
                "dBm",
                vec![("component", "Ethernet1/1")],
                f64::NAN,
                "NaN",
            ),
            "NaN rx_power",
        ),
        (
            MetricSpec::double_gauge(
                "gnmi.transceiver.rx_power",
                "dBm",
                vec![("component", "Ethernet1/1")],
                -2.5,
                "-2.6",
            ),
            "double value/raw_value mismatch",
        ),
        (
            MetricSpec::double_gauge(
                "gnmi.transceiver.voltage",
                "V",
                vec![("channel", "1")],
                3.3,
                "3.3",
            ),
            "transceiver missing component or interface",
        ),
        (
            MetricSpec::counter_with_unit(
                "gnmi.qos.pfc_rx",
                "packets",
                vec![("interface", "Ethernet1/1")],
                10,
            ),
            "wrong UCUM unit for pfc_rx",
        ),
        (
            MetricSpec::counter_with_unit("gnmi.qos.ecn_marked", "1", vec![("queue", "3")], 10),
            "qos missing interface",
        ),
        (
            MetricSpec::uint_gauge(
                "gnmi.collector.puback_latency_ns",
                "ms",
                vec![("worker", "core-0")],
                10,
            ),
            "wrong UCUM unit for puback_latency_ns",
        ),
    ] {
        assert_rejected(VALID_SUBJECT, &wrap_metric(metric), label);
    }
}

#[test]
fn rejects_dimension_placement_trim_and_uniqueness_violations_across_all_maps() {
    for dim in [
        "interface",
        "component",
        "queue",
        "channel",
        "priority",
        "traffic_class",
        "worker",
    ] {
        let mut m_tag = MetricSpec::mtu("port/1", 1500);
        m_tag.tags.push((dim, "v1"));
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_tag),
            &format!("dimension {dim} in metric tags"),
        );

        let mut m_meta = MetricSpec::mtu("port/1", 1500);
        m_meta.meta.push((dim, "v1"));
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_meta),
            &format!("dimension {dim} in metric metadata"),
        );

        let mut pt_meta = PointSpec::valid("port/1", 1500);
        pt_meta.meta.push((dim, "v1"));
        let mut m_pmeta = MetricSpec::mtu("port/1", 1500);
        m_pmeta.points = vec![encode_point(&pt_meta, "1500")];
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(m_pmeta),
            &format!("dimension {dim} in point metadata"),
        );
    }

    let mut trim_tag = MetricSpec::mtu("port/1", 1500);
    trim_tag.tags.push(("custom_dim", " padded "));
    assert_rejected(
        VALID_SUBJECT,
        &wrap_metric(trim_tag),
        "trim-changing custom metric tag",
    );

    for (attrs, label) in [
        (
            vec![("interface", "port/1"), ("queue", " 3 ")],
            "trim-changing queue point attr",
        ),
        (
            vec![("interface", "port/1"), ("queue", "3"), ("queue", "4")],
            "duplicate queue point attr",
        ),
        (
            vec![("interface", "port/1"), ("priority", "*")],
            "wildcard priority point attr",
        ),
        (
            vec![("interface", "port/1"), ("custom_attr", "*")],
            "wildcard custom fallback point attr",
        ),
    ] {
        assert_rejected(
            VALID_SUBJECT,
            &wrap_metric(MetricSpec::counter_with_unit(
                "gnmi.qos.ecn_marked",
                "1",
                attrs,
                10,
            )),
            label,
        );
    }
}

#[test]
fn rejects_wrong_wire_type_on_metric_and_point_fields() {
    // Inject varint field 7 (scale expects fixed64; unset on valid_mtu_metric) into Metric header.
    let mut bad_metric = valid_mtu_metric();
    pb::uint(7, 1, &mut bad_metric);
    let batch = encode_raw_batch(&valid_resource(), &valid_identity(), &bad_metric);
    assert_rejected(VALID_SUBJECT, &batch, "wrong wire type on metric field 7");

    // Inject length-delimited field 1 (value expects fixed64; omitted when 0) into MetricPoint.
    let mut bad_point = encode_point(&PointSpec::valid("port/1", 0), "0");
    pb::bytes(1, b"nope", &mut bad_point);
    let mut bad_m = Vec::new();
    pb::str(1, "gnmi.interface.mtu", &mut bad_m);
    pb::str(2, "gnmi", &mut bad_m);
    pb::uint(3, 1, &mut bad_m);
    pb::str(6, "By", &mut bad_m);
    pb::bytes(20, &bad_point, &mut bad_m);
    let p_batch = encode_raw_batch(&valid_resource(), &valid_identity(), &bad_m);
    assert_rejected(VALID_SUBJECT, &p_batch, "wrong wire type on point field 1");

    // Batch known fields 4..=6 and 20 with wrong wire types.
    let valid_batch = encode_raw_batch(&valid_resource(), &valid_identity(), &valid_mtu_metric());
    for (label, mutate) in [
        (
            "batch ingress_id varint",
            Box::new(|b: &mut Vec<u8>| pb::uint(4, 1, b)) as Box<dyn FnOnce(&mut Vec<u8>)>,
        ),
        (
            "batch ingress_ts len-delim",
            Box::new(|b: &mut Vec<u8>| pb::bytes(5, b"x", b)),
        ),
        (
            "batch emitted_ts len-delim",
            Box::new(|b: &mut Vec<u8>| pb::bytes(6, b"x", b)),
        ),
        (
            "batch metrics varint",
            Box::new(|b: &mut Vec<u8>| pb::uint(20, 1, b)),
        ),
    ] {
        let mut payload = valid_batch.clone();
        mutate(&mut payload);
        assert_rejected(VALID_SUBJECT, &payload, label);
    }

    // Resource and identity attributes (tag 20) with wrong wire type.
    let mut bad_res = valid_resource();
    pb::uint(20, 1, &mut bad_res);
    assert_rejected(
        VALID_SUBJECT,
        &encode_raw_batch(&bad_res, &valid_identity(), &valid_mtu_metric()),
        "resource attributes varint",
    );
    let mut bad_id = valid_identity();
    pb::uint(20, 1, &mut bad_id);
    assert_rejected(
        VALID_SUBJECT,
        &encode_raw_batch(&valid_resource(), &bad_id, &valid_mtu_metric()),
        "identity attributes varint",
    );

    // Metric repeated fields 20, 30, 31, 32 with wrong wire type.
    for tag in [20u32, 30, 31, 32] {
        let mut m = valid_mtu_metric();
        pb::uint(tag, 1, &mut m);
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&valid_resource(), &valid_identity(), &m),
            &format!("metric repeated field {tag} varint"),
        );
    }

    // Point map fields 20, 21 with wrong wire type.
    for tag in [20u32, 21] {
        let m = mtu_with_point_edit(|pt| pb::uint(tag, 1, pt));
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&valid_resource(), &valid_identity(), &m),
            &format!("point map field {tag} varint"),
        );
    }

    // StringMapEntry key (1) and value (2) with wrong wire type.
    for map_tag in [1u32, 2] {
        let mut bad_entry = Vec::new();
        pb::uint(map_tag, 1, &mut bad_entry);
        let mut res = valid_resource();
        pb::bytes(20, &bad_entry, &mut res);
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&res, &valid_identity(), &valid_mtu_metric()),
            &format!("map entry field {map_tag} varint in resource"),
        );
        let m = mtu_with_point_edit(|pt| pb::bytes(21, &bad_entry, pt));
        assert_rejected(
            VALID_SUBJECT,
            &encode_raw_batch(&valid_resource(), &valid_identity(), &m),
            &format!("map entry field {map_tag} varint in point metadata"),
        );
    }

    // Genuinely unknown field numbers remain safely skipped.
    let mut with_unknown = valid_batch;
    pb::uint(99, 42, &mut with_unknown);
    let mut sinks = ndjson_sinks();
    let out = run_gnmi(VALID_SUBJECT, &with_unknown, "", "", &mut sinks);
    assert_eq!(out, TransformOutcome::Stored);
    assert_eq!(rows(&sinks, TableId::TimeseriesMetrics).len(), 1);
}

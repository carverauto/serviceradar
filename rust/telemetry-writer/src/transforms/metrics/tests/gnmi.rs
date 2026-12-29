// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Helpers and positive boundary tests for gNMI `serviceradar.metric.v1` batches.

use super::*;

// Independent v1 vector matching rust/gnmi-collector/src/batch.rs:
// partition = "rack.a", collector = "reader+1", device = "device/7" -> block 022.
pub(super) const VALID_SUBJECT: &str = "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc";
pub(super) const TEST_OBS_NS: u64 = 1_800_000_000_000_000_123;

#[derive(Clone)]
pub(super) struct PointSpec<'a> {
    pub(super) value: f64,
    pub(super) raw_value: &'a str,
    pub(super) raw_type: u64,
    pub(super) observed_ns: u64,
    pub(super) if_index: u64,
    pub(super) attrs: Vec<(&'a str, &'a str)>,
    pub(super) meta: Vec<(&'a str, &'a str)>,
}

impl<'a> PointSpec<'a> {
    pub(super) fn valid(interface: &'a str, raw_value: u64) -> Self {
        Self {
            value: raw_value as f64,
            raw_value: "",
            raw_type: 3,
            observed_ns: TEST_OBS_NS,
            if_index: 0,
            attrs: vec![("interface", interface)],
            meta: vec![],
        }
    }
}

pub(super) fn encode_point(spec: &PointSpec<'_>, owned_raw: &str) -> Vec<u8> {
    let mut point = Vec::new();
    pb::fixed64(1, spec.value.to_bits(), &mut point);
    pb::str(
        2,
        if spec.raw_value.is_empty() {
            owned_raw
        } else {
            spec.raw_value
        },
        &mut point,
    );
    pb::uint(3, spec.raw_type, &mut point);
    if spec.observed_ns > 0 {
        pb::uint(4, spec.observed_ns, &mut point);
    }
    if spec.if_index > 0 {
        pb::uint(7, spec.if_index, &mut point);
    }
    for (k, v) in &spec.attrs {
        pb::bytes(20, &pb::string_entry(k, v), &mut point);
    }
    for (k, v) in &spec.meta {
        pb::bytes(21, &pb::string_entry(k, v), &mut point);
    }
    point
}

#[derive(Clone)]
pub(super) struct MetricSpec<'a> {
    pub(super) name: &'a str,
    pub(super) metric_type: &'a str,
    pub(super) kind: u64,
    pub(super) temporality: u64,
    pub(super) monotonic: bool,
    pub(super) unit: &'a str,
    pub(super) counter_width: u64,
    pub(super) tags: Vec<(&'a str, &'a str)>,
    pub(super) meta: Vec<(&'a str, &'a str)>,
    pub(super) points: Vec<Vec<u8>>,
}

impl<'a> MetricSpec<'a> {
    pub(super) fn counter(name: &'a str, interface: &'a str, value: u64) -> Self {
        let raw = value.to_string();
        Self {
            name,
            metric_type: "gnmi",
            kind: 2,
            temporality: 2,
            monotonic: true,
            unit: "By",
            counter_width: 64,
            tags: vec![],
            meta: vec![],
            points: vec![encode_point(&PointSpec::valid(interface, value), &raw)],
        }
    }

    pub(super) fn mtu(interface: &'a str, value: u64) -> Self {
        let raw = value.to_string();
        Self {
            name: "gnmi.interface.mtu",
            metric_type: "gnmi",
            kind: 1,
            temporality: 0,
            monotonic: false,
            unit: "By",
            counter_width: 0,
            tags: vec![],
            meta: vec![],
            points: vec![encode_point(&PointSpec::valid(interface, value), &raw)],
        }
    }

    pub(super) fn counter_with_unit(
        name: &'a str,
        unit: &'a str,
        attrs: Vec<(&'a str, &'a str)>,
        value: u64,
    ) -> Self {
        let raw = value.to_string();
        let pt = PointSpec {
            value: value as f64,
            raw_value: "",
            raw_type: 3,
            observed_ns: TEST_OBS_NS,
            if_index: 0,
            attrs,
            meta: vec![],
        };
        Self {
            name,
            metric_type: "gnmi",
            kind: 2,
            temporality: 2,
            monotonic: true,
            unit,
            counter_width: 64,
            tags: vec![],
            meta: vec![],
            points: vec![encode_point(&pt, &raw)],
        }
    }

    pub(super) fn uint_gauge(
        name: &'a str,
        unit: &'a str,
        attrs: Vec<(&'a str, &'a str)>,
        value: u64,
    ) -> Self {
        let raw = value.to_string();
        let pt = PointSpec {
            value: value as f64,
            raw_value: "",
            raw_type: 3,
            observed_ns: TEST_OBS_NS,
            if_index: 0,
            attrs,
            meta: vec![],
        };
        Self {
            name,
            metric_type: "gnmi",
            kind: 1,
            temporality: 0,
            monotonic: false,
            unit,
            counter_width: 0,
            tags: vec![],
            meta: vec![],
            points: vec![encode_point(&pt, &raw)],
        }
    }

    pub(super) fn double_gauge(
        name: &'a str,
        unit: &'a str,
        attrs: Vec<(&'a str, &'a str)>,
        value: f64,
        raw: &'a str,
    ) -> Self {
        let pt = PointSpec {
            value,
            raw_value: raw,
            raw_type: 1,
            observed_ns: TEST_OBS_NS,
            if_index: 0,
            attrs,
            meta: vec![],
        };
        Self {
            name,
            metric_type: "gnmi",
            kind: 1,
            temporality: 0,
            monotonic: false,
            unit,
            counter_width: 0,
            tags: vec![],
            meta: vec![],
            points: vec![encode_point(&pt, raw)],
        }
    }
}

pub(super) fn encode_batch(
    partition: &str,
    collector: &str,
    device: &str,
    agent_id: &str,
    gateway_id: &str,
    source: &str,
    metrics: &[MetricSpec<'_>],
) -> Vec<u8> {
    let mut resource = Vec::new();
    if !agent_id.is_empty() {
        pb::str(1, agent_id, &mut resource);
    }
    if !gateway_id.is_empty() {
        pb::str(2, gateway_id, &mut resource);
    }
    pb::str(3, partition, &mut resource);
    pb::str(9, device, &mut resource);

    let mut identity = Vec::new();
    pb::str(1, source, &mut identity);
    pb::str(2, "serviceradar.metric.v1", &mut identity);
    pb::str(3, collector, &mut identity);
    pb::str(4, "collector", &mut identity);

    let mut out = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut out);
    pb::bytes(2, &resource, &mut out);
    pb::bytes(3, &identity, &mut out);
    pb::str(4, "ingress-gnmi-1", &mut out);

    for m in metrics {
        let mut buf = Vec::new();
        pb::str(1, m.name, &mut buf);
        pb::str(2, m.metric_type, &mut buf);
        pb::uint(3, m.kind, &mut buf);
        if m.temporality > 0 {
            pb::uint(4, m.temporality, &mut buf);
        }
        if m.monotonic {
            pb::uint(5, 1, &mut buf);
        }
        pb::str(6, m.unit, &mut buf);
        if m.counter_width > 0 {
            pb::uint(8, m.counter_width, &mut buf);
        }
        for p in &m.points {
            pb::bytes(20, p, &mut buf);
        }
        for (k, v) in &m.tags {
            pb::bytes(30, &pb::string_entry(k, v), &mut buf);
        }
        for (k, v) in &m.meta {
            pb::bytes(31, &pb::string_entry(k, v), &mut buf);
        }
        pb::bytes(20, &buf, &mut out);
    }
    out
}

pub(super) fn encode_raw_batch(resource: &[u8], identity: &[u8], metric: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut out);
    pb::bytes(2, resource, &mut out);
    pb::bytes(3, identity, &mut out);
    pb::str(4, "ingress-gnmi-1", &mut out);
    pb::bytes(20, metric, &mut out);
    out
}

pub(super) fn valid_resource() -> Vec<u8> {
    let mut r = Vec::new();
    pb::str(3, "rack.a", &mut r);
    pb::str(9, "device/7", &mut r);
    r
}

pub(super) fn valid_identity() -> Vec<u8> {
    let mut id = Vec::new();
    pb::str(1, "gnmi", &mut id);
    pb::str(2, "serviceradar.metric.v1", &mut id);
    pb::str(3, "reader+1", &mut id);
    pb::str(4, "collector", &mut id);
    id
}

pub(super) fn valid_mtu_metric() -> Vec<u8> {
    let mut m = Vec::new();
    pb::str(1, "gnmi.interface.mtu", &mut m);
    pb::str(2, "gnmi", &mut m);
    pb::uint(3, 1, &mut m);
    pb::str(6, "By", &mut m);
    pb::bytes(
        20,
        &encode_point(&PointSpec::valid("port/1", 1500), "1500"),
        &mut m,
    );
    m
}

pub(super) fn run_gnmi(
    subject: &str,
    payload: &[u8],
    hdr_agent: &str,
    hdr_partition: &str,
    sinks: &mut [TableRowSink],
) -> TransformOutcome {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut m = msg(subject, payload);
    m.ingest_agent_id = hdr_agent;
    m.ingest_partition = hdr_partition;
    transform(
        &m,
        &ctx,
        &mut arena,
        sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap()
}

#[test]
fn valid_gnmi_batch_projects_exact_values_and_ignores_spoofed_headers() {
    let payload = encode_batch(
        "rack.a",
        "reader+1",
        "device/7",
        "",
        "",
        "gnmi",
        &[
            MetricSpec::counter("gnmi.interface.in_octets", "port/1", 9_007_199_254_740_993),
            MetricSpec::counter("gnmi.interface.out_octets", "port/1", u64::MAX),
            MetricSpec::mtu("port/1", 1500),
        ],
    );
    let mut sinks = ndjson_sinks();
    let out = run_gnmi(
        VALID_SUBJECT,
        &payload,
        "spoof-agent",
        "spoof-part",
        &mut sinks,
    );
    assert_eq!(out, TransformOutcome::Stored);

    let stored = rows(&sinks, TableId::TimeseriesMetrics);
    assert_eq!(stored.len(), 3);
    assert_eq!(stored[0]["metric_name"], "gnmi.interface.in_octets");
    assert_eq!(stored[0]["metric_type"], "gnmi");
    assert_eq!(stored[0]["device_id"], "device/7");
    assert_eq!(stored[0]["partition"], "rack.a");
    assert_eq!(stored[0]["agent_id"], "");
    assert!(stored[0]["target_device_ip"].is_null());
    assert_eq!(stored[0]["unit"], "By");
    assert_eq!(stored[0]["counter_width"], 64);
    assert_eq!(stored[0]["is_delta"], false);
    assert!(stored[0]["if_index"].is_null());
    assert_eq!(stored[0]["tags"]["interface"], "port/1");
    assert_eq!(stored[0]["tags"]["source"], "gnmi");
    assert_eq!(stored[0]["tags"]["producer_id"], "reader+1");
    assert_eq!(stored[0]["tags"]["producer_kind"], "collector");
    assert_eq!(stored[0]["metadata"]["raw_value"], "9007199254740993");
    assert_eq!(stored[0]["metadata"]["raw_value_type"], "uint64");
    assert_eq!(stored[0]["metadata"]["kind"], "sum");
    assert_eq!(stored[0]["metadata"]["temporality"], "cumulative");
    assert_eq!(stored[0]["metadata"]["is_monotonic"], true);

    assert_eq!(stored[1]["metric_name"], "gnmi.interface.out_octets");
    assert_eq!(stored[1]["metadata"]["raw_value"], u64::MAX.to_string());

    assert_eq!(stored[2]["metric_name"], "gnmi.interface.mtu");
    assert_eq!(stored[2]["value"], 1500.0);
    assert!(stored[2]["counter_width"].is_null());
    assert_eq!(stored[2]["metadata"]["kind"], "gauge");
    assert_eq!(stored[2]["metadata"]["raw_value"], "1500");
}

#[test]
fn handles_out_of_order_metric_fields_via_second_pass_and_empty_disallowed_resource() {
    let mut resource = Vec::new();
    pb::str(1, "", &mut resource);
    pb::str(4, "", &mut resource);
    pb::str(5, "", &mut resource);
    pb::str(3, "rack.a", &mut resource);
    pb::str(9, "device/7", &mut resource);

    let encode_ooo = |mtu: u64| {
        let raw = mtu.to_string();
        let mut m = Vec::new();
        pb::bytes(
            20,
            &encode_point(&PointSpec::valid("port/1", mtu), &raw),
            &mut m,
        );
        pb::str(1, "gnmi.interface.mtu", &mut m);
        pb::str(2, "gnmi", &mut m);
        pb::uint(3, 1, &mut m);
        pb::str(6, "By", &mut m);
        m
    };

    let mut sinks = ndjson_sinks();
    let payload = encode_raw_batch(&resource, &valid_identity(), &encode_ooo(1500));
    let out = run_gnmi(VALID_SUBJECT, &payload, "", "", &mut sinks);
    assert_eq!(out, TransformOutcome::Stored);
    let stored = rows(&sinks, TableId::TimeseriesMetrics);
    assert_eq!(stored.len(), 1);
    assert_eq!(stored[0]["metric_name"], "gnmi.interface.mtu");
    assert_eq!(stored[0]["metadata"]["raw_value"], "1500");

    let mut sinks = ndjson_sinks();
    let invalid_ooo = encode_raw_batch(
        &resource,
        &valid_identity(),
        &encode_ooo(u64::from(u16::MAX) + 1),
    );
    let out = run_gnmi(VALID_SUBJECT, &invalid_ooo, "", "", &mut sinks);
    assert!(
        matches!(out, TransformOutcome::DeadLetter { .. }),
        "ooo invalid mtu: {out:?}"
    );
    assert_eq!(rows(&sinks, TableId::TimeseriesMetrics).len(), 0);

    let mut late_bad_header = valid_mtu_metric();
    pb::uint(4, 2, &mut late_bad_header);
    let mut sinks = ndjson_sinks();
    let out = run_gnmi(
        VALID_SUBJECT,
        &encode_raw_batch(&resource, &valid_identity(), &late_bad_header),
        "",
        "",
        &mut sinks,
    );
    assert!(
        matches!(out, TransformOutcome::DeadLetter { .. }),
        "late header violation: {out:?}"
    );
    assert_eq!(rows(&sinks, TableId::TimeseriesMetrics).len(), 0);
}

#[test]
fn accepts_ai_fabric_optics_dom_and_collector_self_telemetry_with_ucum_units() {
    let payload = encode_batch(
        "rack.a",
        "reader+1",
        "device/7",
        "",
        "",
        "gnmi",
        &[
            MetricSpec::counter_with_unit(
                "gnmi.interface.in_errors",
                "1",
                vec![("interface", "Ethernet1/1")],
                42,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.interface.out_errors",
                "1",
                vec![("interface", "Ethernet1/1")],
                3,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.interface.in_discards",
                "1",
                vec![("interface", "Ethernet1/1")],
                7,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.interface.out_discards",
                "1",
                vec![("interface", "Ethernet1/1")],
                9,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.interface.fcs_errors",
                "1",
                vec![("interface", "Ethernet1/1")],
                1,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.qos.ecn_marked",
                "1",
                vec![
                    ("interface", "Ethernet1/1"),
                    ("queue", "3"),
                    ("traffic_class", "rocev2"),
                ],
                500,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.qos.pfc_rx",
                "1",
                vec![("interface", "Ethernet1/1"), ("priority", "3")],
                120,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.qos.pfc_tx",
                "1",
                vec![("interface", "Ethernet1/1"), ("priority", "3")],
                15,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.qos.cnp_rx",
                "1",
                vec![("interface", "Ethernet1/1"), ("queue", "3")],
                88,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.qos.cnp_tx",
                "1",
                vec![("interface", "Ethernet1/1"), ("queue", "3")],
                44,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.qos.queue_drops",
                "1",
                vec![("interface", "Ethernet1/1"), ("queue", "3")],
                2,
            ),
            MetricSpec::uint_gauge(
                "gnmi.qos.buffer_watermark",
                "By",
                vec![("interface", "Ethernet1/1"), ("queue", "3")],
                65536,
            ),
            MetricSpec::double_gauge(
                "gnmi.transceiver.tx_power",
                "dBm",
                vec![("component", "Ethernet1/1"), ("channel", "1")],
                -2.25,
                "-2.25",
            ),
            MetricSpec::double_gauge(
                "gnmi.transceiver.rx_power",
                "dBm",
                vec![("component", "Ethernet1/1"), ("channel", "1")],
                -3.5,
                "-3.5",
            ),
            MetricSpec::double_gauge(
                "gnmi.transceiver.temperature",
                "Cel",
                vec![("component", "Ethernet1/1")],
                43.75,
                "43.75",
            ),
            MetricSpec::double_gauge(
                "gnmi.transceiver.voltage",
                "V",
                vec![("component", "Ethernet1/1")],
                3.31,
                "3.31",
            ),
            MetricSpec::double_gauge(
                "gnmi.transceiver.pre_fec_ber",
                "1",
                vec![("component", "Ethernet1/1")],
                1.5e-8,
                "0.000000015",
            ),
            MetricSpec::counter_with_unit(
                "gnmi.transceiver.post_fec_uncorrectable",
                "1",
                vec![("component", "Ethernet1/1")],
                0,
            ),
            MetricSpec::uint_gauge(
                "gnmi.collector.active_sessions",
                "1",
                vec![("worker", "core-0")],
                12,
            ),
            MetricSpec::uint_gauge(
                "gnmi.collector.publish_queue_depth",
                "1",
                vec![("worker", "core-0")],
                4,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.collector.reconnects",
                "1",
                vec![("worker", "core-0")],
                2,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.collector.dropped_points",
                "1",
                vec![("worker", "core-0")],
                0,
            ),
            MetricSpec::counter_with_unit(
                "gnmi.collector.gap_events",
                "1",
                vec![("worker", "core-0")],
                1,
            ),
            MetricSpec::uint_gauge(
                "gnmi.collector.puback_latency_ns",
                "ns",
                vec![("worker", "core-0")],
                245_000,
            ),
        ],
    );
    let mut sinks = ndjson_sinks();
    let out = run_gnmi(VALID_SUBJECT, &payload, "", "", &mut sinks);
    assert_eq!(out, TransformOutcome::Stored);

    let stored = rows(&sinks, TableId::TimeseriesMetrics);
    assert_eq!(stored.len(), 24);
    assert_eq!(stored[5]["metric_name"], "gnmi.qos.ecn_marked");
    assert_eq!(stored[5]["unit"], "1");
    assert_eq!(stored[5]["tags"]["queue"], "3");
    assert_eq!(stored[5]["tags"]["traffic_class"], "rocev2");
    assert_eq!(stored[11]["metric_name"], "gnmi.qos.buffer_watermark");
    assert_eq!(stored[11]["unit"], "By");
    assert_eq!(stored[12]["metric_name"], "gnmi.transceiver.tx_power");
    assert_eq!(stored[12]["unit"], "dBm");
    assert_eq!(stored[12]["value"], -2.25);
    assert_eq!(stored[12]["metadata"]["raw_value_type"], "double");
    assert_eq!(stored[14]["unit"], "Cel");
    assert_eq!(stored[15]["unit"], "V");
    assert_eq!(
        stored[23]["metric_name"],
        "gnmi.collector.puback_latency_ns"
    );
    assert_eq!(stored[23]["unit"], "ns");
    assert_eq!(stored[23]["tags"]["worker"], "core-0");
}

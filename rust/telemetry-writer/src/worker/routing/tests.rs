use super::*;
use crate::worker::config::{default_enabled_datasets, is_exposure};

#[test]
fn only_native_bmp_subjects_get_routing_consumers() {
    assert_eq!(
        logical_dataset("arancini.updates.example"),
        DatasetId::AnalyticsSignals
    );
    assert_eq!(
        logical_dataset("arancini.peers.example"),
        DatasetId::AnalyticsSignals
    );
    assert_eq!(
        logical_dataset("arancini.routers.example"),
        DatasetId::BmpRouterState
    );
    assert_eq!(logical_dataset("bmp.events.example"), DatasetId::Default);
    assert!(partition("bmp.events.v1.b024.example").is_none());
    assert!(
        !active_bindings(&[DatasetId::AnalyticsSignals])
            .iter()
            .any(|b| b.consumer == "BMP_CAUSAL")
    );
}

#[test]
fn concrete_extra_flow_subjects_match_core_durables() {
    let raw = "flows.raw.example, flows.raw.netflow,flows.raw.example,flows.raw.>";
    assert_eq!(
        flow_durables("example-writer", raw),
        ["example-writer-flow-example-4a301c4f"]
    );
}

#[test]
fn durable_names_match_event_writer_form() {
    assert_eq!(
        durable_name(DEFAULT_CONSUMER_BASE, "EVENTS"),
        "serviceradar-event-writer-events"
    );
    assert_eq!(
        durable_name(DEFAULT_CONSUMER_BASE, "NETFLOW_RAW"),
        "serviceradar-event-writer-netflow-raw"
    );
    assert_eq!(
        durable_name(DEFAULT_CONSUMER_BASE, "SNMP_TRAPS"),
        "serviceradar-event-writer-snmp-traps"
    );
    assert_eq!(
        block_durable_name(DEFAULT_CONSUMER_BASE, "SNMP_TRAPS", 7),
        "serviceradar-event-writer-snmp-traps-b007"
    );
    assert_eq!(
        block_durable_name(DEFAULT_CONSUMER_BASE, "LOGS", 127),
        "serviceradar-event-writer-logs-b127"
    );
    assert_eq!(durable_name("base", "__"), "base-stream");
}

#[test]
fn exposure_bindings_are_dropped_without_starrocks() {
    let bindings = active_bindings(&default_enabled_datasets(false));
    assert!(!bindings.iter().any(|b| is_exposure(b.dataset)));
    assert!(bindings.iter().any(|b| b.consumer == "LOGS"));
    let with_sr = active_bindings(&default_enabled_datasets(true));
    assert!(
        with_sr
            .iter()
            .any(|b| b.dataset == DatasetId::ExposureSnapshots)
    );
    assert!(!with_sr.iter().any(|b| b.dataset == DatasetId::AxisMqtt));
    let mqtt = active_bindings(&[DatasetId::AxisMqtt]);
    assert_eq!(mqtt.len(), 1);
    assert_eq!(mqtt[0].stream, "MQTT_EVENTS");
}

#[test]
fn subjects_route_like_the_event_writer_pipeline() {
    assert_eq!(partition("logs.v1.b017.example"), Some(("logs", "example")));
    assert_eq!(partition("logs.custom.v1.b017.example"), None);
    assert_eq!(logical_dataset("telemetry.sysmon"), DatasetId::Default);
    use DatasetId::*;
    let cases = [
        ("events.syslog.processed", Events, Default),
        ("events.flow.attribution", Events, FlowAttributionUpdates),
        ("events.ocsf.processed", Events, Events),
        ("events.v1.b017.example", Events, Events),
        ("events.otlp.logs", Events, Events),
        ("logs.otel.processed", Logs, Logs),
        ("logs.custom.region.example", Logs, Logs),
        ("logs.v1.b017.custom.region.example", Logs, Logs),
        ("metrics.v1.b127.custom.region.example", Metrics, Metrics),
        ("pdns.ocsf.v1.b000.example", PowerDns, PowerDns),
        ("logs.v1.b128.custom", Logs, Logs),
        (
            "exposure.dimensions.cve",
            ExposureDimensions,
            ExposureDimensions,
        ),
        (
            "exposure.snapshot.page",
            ExposureSnapshots,
            ExposureSnapshots,
        ),
        (
            "telemetry.edge-record-recovery.v1",
            EdgeRecordRecovery,
            EdgeRecordRecovery,
        ),
        (
            "telemetry.edge-record.v1.bulk.p01.metrics.v1",
            EdgeRecord,
            EdgeRecord,
        ),
        ("metrics.sysmon", Metrics, Metrics),
        ("arancini.routers.r1", BmpRouterState, BmpRouterState),
        ("falcon.logs", Falco, Default),
        ("falco.logs", Falco, Falco),
        ("flows.raw.example", Flows, Flows),
        ("flows.raw.netflow", Flows, Flows),
        ("inventory.k8s.nodes", K8sNodes, K8sNodes),
    ];
    let settings = serde_json::from_str(r#"{"otlp_log_subjects":["events.example"]}"#).unwrap();
    for (raw, binding, expected) in cases {
        let mut scratch = crate::transforms::logs::wire::StackStr::new();
        let subject = logical_subject(raw, &mut scratch);
        assert_eq!(
            delivery_dataset(binding, raw, &subject, None, None, 0, Some(&settings)),
            Ok(expected),
            "{raw}"
        );
    }
}

#[hegel::test]
fn explicit_extensions_get_one_durable_per_concrete_subject(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let id = tc.draw(gs::integers::<u32>());
    let kind = tc.draw(gs::sampled_from(&[
        "netflow", "sflow", ">", "*", "a.b.*", "",
    ]));
    let subject = format!("flows.raw.example.{id}");
    let disallowed = format!("flows.raw.{kind},flow.attributed.{id},events.{id}");
    let configured = format!(" {subject}, {disallowed}, {subject}, ");

    let expected = flow_durables("example-writer", &subject);
    assert_eq!(expected.len(), 1);
    assert!(flow_durables("example-writer", &disallowed).is_empty());
    assert_eq!(flow_durables("example-writer", &configured), expected);
}

#[test]
fn gnmi_preserves_authoritative_metric_block_and_selects_the_event_codec_before_export_headers() {
    use crate::transforms::logs::wire::StackStr;
    use DatasetId::{Events, Metrics};
    let mut scratch = StackStr::new();
    let metric = "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc";
    let subject = logical_subject(metric, &mut scratch);
    assert_eq!(subject, metric);
    assert_eq!(
        delivery_dataset(Metrics, metric, &subject, None, None, 0, None),
        Ok(Metrics)
    );

    for (raw, expected) in [
        ("events.v1.b000.ocsf.gnmi", "events.ocsf.gnmi"),
        ("events.v1.b127.ocsf.gnmi", "events.ocsf.gnmi"),
        ("events.ocsf.gnmi.v1", "events.ocsf.gnmi.v1"),
    ] {
        let mut scratch = StackStr::new();
        let subject = logical_subject(raw, &mut scratch);
        assert_eq!(subject, expected);
        for (content, signal) in [(None, None), (Some("application/x-protobuf"), Some("logs"))] {
            assert_eq!(
                delivery_dataset(Events, raw, &subject, content, signal, 0, None),
                Ok(Events)
            );
        }
    }
}

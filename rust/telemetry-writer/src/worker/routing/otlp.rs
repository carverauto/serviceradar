use super::{DatasetId, logical_dataset};
use crate::transforms::TransformOutcome;
use crate::transforms::events::collector::{EventCodec, event_codec};

fn otlp_dataset(
    subject: &str,
    settings: Option<&snapshot_client::TelemetryWriterSettingsSnapshot>,
) -> Option<DatasetId> {
    let direct = |prefix: &str| {
        prefix == "events.otlp"
            || settings.is_some_and(|s| s.otlp_prefixes.iter().any(|p| p == prefix))
    };
    if subject.strip_suffix(".traces.raw").is_some_and(direct) {
        return Some(DatasetId::OtelTraces);
    }
    if subject
        .strip_suffix(".metrics.raw")
        .or_else(|| subject.strip_suffix(".metrics.derived"))
        .is_some_and(direct)
    {
        return Some(DatasetId::OtelMetrics);
    }
    if settings.is_some_and(|s| s.otlp_log_subjects.iter().any(|name| name == subject)) {
        return Some(DatasetId::Logs);
    }

    (subject == "events.otlp.logs").then_some(DatasetId::Logs)
}

pub(crate) fn delivery_dataset(
    binding: DatasetId,
    raw: &str,
    subject: &str,
    content_type: Option<&str>,
    signal: Option<&str>,
    attempt: u32,
    settings: Option<&snapshot_client::TelemetryWriterSettingsSnapshot>,
) -> Result<DatasetId, TransformOutcome> {
    let shared = matches!(binding, DatasetId::Logs | DatasetId::Events);
    let protobuf = content_type.is_some_and(|v| v.eq_ignore_ascii_case("application/x-protobuf"));
    // A gNMI KeyValueList is never an OTLP export. Headers cannot turn it
    // into a different signal or bypass the event validator.
    if shared && (signal.is_some() || protobuf) && event_codec(binding, subject) == EventCodec::Gnmi
    {
        return Ok(DatasetId::Events);
    }
    if (shared || protobuf)
        && let Some(signal) = signal
    {
        let tagged = match signal {
            "logs" => Some(DatasetId::Logs),
            "traces" => Some(DatasetId::OtelTraces),
            "metrics_raw" | "metrics_derived" => Some(DatasetId::OtelMetrics),
            _ => None,
        };
        if let Some(target) = tagged {
            if shared || binding == target {
                return Ok(target);
            }
            if matches!(
                binding,
                DatasetId::OtelMetrics
                    | DatasetId::OtelTraces
                    | DatasetId::PowerDns
                    | DatasetId::Falco
                    | DatasetId::RumBeacons
                    | DatasetId::AvailabilityTransitions
                    | DatasetId::AnalyticsSignals
            ) {
                return Err(TransformOutcome::DeadLetter {
                    reason: "conflicting_otlp_signal".to_owned(),
                    detail: signal.to_owned(),
                });
            }
        }
    }
    let dataset = logical_dataset(subject);
    if shared {
        if protobuf {
            if let Some(target) = otlp_dataset(raw, settings).or_else(|| {
                (raw != subject)
                    .then(|| otlp_dataset(subject, settings))
                    .flatten()
            }) {
                return Ok(target);
            }
            let fallback = if subject.ends_with(".traces.raw") {
                Some(DatasetId::OtelTraces)
            } else if subject.ends_with(".metrics.raw") || subject.ends_with(".metrics.derived") {
                Some(DatasetId::OtelMetrics)
            } else if binding == DatasetId::Logs {
                return Ok(DatasetId::Logs);
            } else {
                subject.ends_with(".logs").then_some(DatasetId::Logs)
            };
            if attempt == 0 {
                return Err(TransformOutcome::DeferRetry);
            }
            return fallback.ok_or_else(|| TransformOutcome::DeadLetter {
                reason: "unknown_otlp_signal".to_owned(),
                detail: subject.to_owned(),
            });
        }
        if binding == DatasetId::Logs && dataset == DatasetId::Default {
            return Ok(DatasetId::Logs);
        }
    }
    Ok(dataset)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dedicated_consumers_never_decode_tagged_logs_as_other_signals() {
        use DatasetId::*;
        let proto = Some("application/x-protobuf");
        for (binding, name) in [
            (OtelMetrics, "otel.metrics.raw"),
            (OtelTraces, "otel.traces.raw"),
            (PowerDns, "pdns.ocsf"),
            (Falco, "falco.logs"),
            (RumBeacons, "rum.beacons.example"),
            (AvailabilityTransitions, "availability.transitions.example"),
            (AnalyticsSignals, "arancini.peers.example"),
            (AnalyticsSignals, "siem.events.example"),
        ] {
            assert!(matches!(
                delivery_dataset(binding, name, name, proto, Some("logs"), 0, None),
                Err(TransformOutcome::DeadLetter { .. })
            ));
        }
        let name = "otel.metrics.raw";
        assert_eq!(
            delivery_dataset(OtelMetrics, name, name, proto, Some("metrics_raw"), 0, None),
            Ok(OtelMetrics)
        );
    }

    #[test]
    fn configured_routes_require_wire_evidence_on_shared_subjects() {
        use DatasetId::{Events, FlowAttributionUpdates, Logs};
        for (tail, expected) in [
            ("analytics.inventory.lifecycle", Events),
            ("analytics.prediction.transition", Events),
            ("flow.attribution", FlowAttributionUpdates),
            ("example.traces.raw", Events),
        ] {
            let name = format!("events.{tail}");
            let partitioned = format!("events.v1.b017.{tail}");
            for raw in [&name, &partitioned] {
                let settings = serde_json::from_value(serde_json::json!({
                    "otlp_log_subjects":[raw], "otlp_prefixes":["events.example"]
                }))
                .unwrap();
                for binding in [Events, Logs] {
                    for content in [None, Some("application/json")] {
                        assert_eq!(
                            delivery_dataset(
                                binding,
                                raw,
                                &name,
                                content,
                                None,
                                0,
                                Some(&settings)
                            ),
                            Ok(expected)
                        );
                    }
                    assert_eq!(
                        delivery_dataset(
                            binding,
                            raw,
                            &name,
                            None,
                            Some("logs"),
                            0,
                            Some(&settings)
                        ),
                        Ok(Logs)
                    );
                }
            }
        }
    }

    #[test]
    fn direct_leaf_protobuf_waits_for_the_routing_snapshot() {
        use DatasetId::{Events, Logs, OtelMetrics, OtelTraces};
        let settings = serde_json::from_str(
            r#"{"otlp_prefixes":["events.example","edge.example"],
                "otlp_log_subjects":["collectorlogs","events.example.logs","events.v1.b127.custom"]}"#,
        ).unwrap();
        let proto = Some("application/x-protobuf");
        for (raw, subject, expected) in [
            ("events.example.logs", "events.example.logs", Logs),
            ("events.v1.b127.custom", "events.custom", Logs),
            (
                "events.example.metrics.raw",
                "events.example.metrics.raw",
                OtelMetrics,
            ),
            (
                "events.example.metrics.derived",
                "events.example.metrics.derived",
                OtelMetrics,
            ),
            (
                "events.example.traces.raw",
                "events.example.traces.raw",
                OtelTraces,
            ),
            (
                "edge.example.traces.raw",
                "edge.example.traces.raw",
                OtelTraces,
            ),
        ] {
            assert_eq!(
                delivery_dataset(Events, raw, subject, proto, None, 0, None),
                Err(TransformOutcome::DeferRetry)
            );
            assert_eq!(
                delivery_dataset(Events, raw, subject, proto, None, 0, Some(&settings)),
                Ok(expected)
            );
        }
        assert_eq!(otlp_dataset("collectorlogs", Some(&settings)), Some(Logs));
        assert_eq!(
            otlp_dataset("events.otlp.traces.raw", None),
            Some(OtelTraces)
        );
        assert_eq!(
            otlp_dataset("events.otlp.metrics.raw", None),
            Some(OtelMetrics)
        );
        assert_eq!(
            otlp_dataset("events.otlp.metrics.derived", None),
            Some(OtelMetrics)
        );
        let other = "events.other.metrics.raw";
        assert_eq!(
            delivery_dataset(Events, other, other, None, None, 0, Some(&settings)),
            Ok(Events)
        );
    }

    #[test]
    fn buffered_exports_drain_after_assignment_retirement() {
        use DatasetId::{Events, Logs, OtelMetrics, OtelTraces};
        let proto = Some("application/x-protobuf");
        for (signal, suffix, expected) in [
            ("logs", "logs", Logs),
            ("traces", "traces.raw", OtelTraces),
            ("metrics_raw", "metrics.raw", OtelMetrics),
            ("metrics_derived", "metrics.derived", OtelMetrics),
        ] {
            let name = format!("events.old.{suffix}");
            assert_eq!(
                delivery_dataset(Events, &name, &name, proto, Some(signal), 0, None),
                Ok(expected)
            );
            assert_eq!(
                delivery_dataset(Events, &name, &name, proto, None, 1, None),
                Ok(expected)
            );
        }
        let name = "events.old.custom";
        assert_eq!(
            delivery_dataset(Events, name, name, proto, Some("logs"), 0, None),
            Ok(Logs)
        );
        assert_eq!(
            delivery_dataset(Events, name, name, proto, None, 0, None),
            Err(TransformOutcome::DeferRetry)
        );
        assert!(matches!(
            delivery_dataset(Events, name, name, proto, None, 1, None),
            Err(TransformOutcome::DeadLetter { .. })
        ));
    }
}

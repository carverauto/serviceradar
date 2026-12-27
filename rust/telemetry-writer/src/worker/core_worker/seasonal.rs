use super::TransformOutputs;
use crate::transforms::push_candidate_with_limit;
use serde_json::Value;
use std::time::Instant;

pub(super) trait Lookup {
    async fn window(&self, source: &str, series: &str, timestamp_ns: i64) -> Result<&'static str, ()>;
}

impl Lookup for async_nats::Client {
    async fn window(&self, source: &str, series: &str, timestamp_ns: i64) -> Result<&'static str, ()> {
        let request = serde_json::to_vec(&(source, series, timestamp_ns)).map_err(|_| ())?;
        let reply = self.request("serviceradar.telemetry_writer.seasonal", request.into())
            .await.map_err(|_| ())?;
        match reply.payload.as_ref() {
            b"pass" => Ok("pass"),
            b"suppress" => Ok("suppress"),
            b"escalate" => Ok("escalate"),
            _ => Err(()),
        }
    }
}

fn target(event: &Value) -> Option<(&'static str, &str)> {
    let unmapped = &event["unmapped"];
    let nonempty = |v: &&Value| v.as_object().is_some_and(|m| !m.is_empty());
    let attrs = unmapped.get("log_attributes").filter(nonempty).unwrap_or(unmapped);
    let resource = unmapped.get("log_resource_attributes").filter(nonempty).unwrap_or(&event["metadata"]);
    let anomaly = &attrs["anomaly"];
    let event_type = attrs.get("event_type").or_else(|| resource.get("event_type"))?.as_str()?;
    let state = anomaly.get("state").or_else(|| attrs.get("anomaly.state"))?.as_str()?;
    let verdict = [
        &attrs["verdict_source"], &anomaly["verdict_source"],
        &resource["service_radar.verdict_source"], &resource["service_radar"]["verdict_source"],
        &resource["serviceradar.verdict_source"], &resource["serviceradar"]["verdict_source"],
    ].into_iter().find(|v| !v.is_null() && v.as_bool() != Some(false))?;
    let matches = |value: &str, options: &[&str]| options.iter().any(|s| value.eq_ignore_ascii_case(s));
    if verdict != "edge-spike" || !matches(event_type, &["anomaly", "anomaly_detection"])
        || !matches(state, &["open", "anomaly_open", "anomalous"]) {
        return None;
    }
    let class = anomaly.get("metric_class").or_else(|| attrs.get("anomaly.metric_class"))?.as_str()?;
    let source = if matches(class, &["cpu", "sysmon.cpu"]) {
        "cpu_seasonal"
    } else if matches(class, &["memory", "mem", "sysmon.memory", "sysmon.mem"]) {
        "memory_seasonal"
    } else {
        return None;
    };
    let series = anomaly.get("series_key").or_else(|| attrs.get("anomaly.series_key"))?.as_str()?;
    (!series.is_empty()).then_some((source, series))
}

pub(super) fn needed(out: &TransformOutputs) -> bool {
    out.candidates.iter().chain(&out.deferred_candidates).any(|c| c.seasonal_disposition == "pending")
}

pub(super) async fn resolve(out: &mut TransformOutputs, lookup: &impl Lookup, limit: usize, deadline: Instant) -> Result<(), ()> {
    let inline = std::mem::take(&mut out.candidates);
    let deferred = std::mem::take(&mut out.deferred_candidates);
    for mut c in inline.into_iter().chain(deferred) {
        if c.seasonal_disposition == "pending" {
            let event: Value = serde_json::from_str(&c.inline_payload_json).map_err(|_| ())?;
            c.seasonal_disposition = "pass".into();
            if let Some((source, series)) = target(&event) {
                if Instant::now() >= deadline { return Err(()); }
                let action = tokio::time::timeout_at(deadline.into(),
                    lookup.window(source, series, c.record_timestamp_ns)).await.map_err(|_| ())??;
                if action == "suppress" {
                    continue;
                }
                c.seasonal_disposition = action.into();
            }
        }
        if c.truncated_to_reference {
            out.deferred_candidates.push(c);
        } else {
            push_candidate_with_limit(out, c, limit, None);
        }
    }
    Ok(())
}

#[test]
fn seasonal_sources_follow_core_precedence() {
    for resource in [
        serde_json::json!({"service_radar.verdict_source":"edge-spike"}),
        serde_json::json!({"service_radar":{"verdict_source":"edge-spike"}}),
        serde_json::json!({"serviceradar.verdict_source":"edge-spike"}),
        serde_json::json!({"serviceradar":{"verdict_source":"edge-spike"}}),
    ] {
        let mut event = serde_json::json!({"unmapped":{
            "log_resource_attributes": resource,
            "log_attributes":{"event_type":"ANOMALY", "anomaly.state":"OPEN",
                "anomaly.series_key":"mem-a", "anomaly.metric_class":"MEM"}
        }});
        assert_eq!(target(&event), Some(("memory_seasonal", "mem-a")));
        event["unmapped"]["log_attributes"]["verdict_source"] = "other".into();
        assert_eq!(target(&event), None);
    }
}

#[tokio::test]
async fn current_window_overrides_spoofed_disposition_before_truncation() {
    use std::time::Duration;
    struct Window(&'static str);
    impl Lookup for Window {
        async fn window(&self, source: &str, series: &str, ns: i64) -> Result<&'static str, ()> {
            assert_eq!((source, series, ns), ("cpu_seasonal", "cpu-a", 42));
            if self.0 == "slow" {
                tokio::time::sleep(Duration::from_millis(300)).await;
                return Ok("pass");
            }
            if self.0 == "error" { Err(()) } else { Ok(self.0) }
        }
    }
    for (action, expected) in [("suppress", None), ("escalate", Some("escalate")), ("pass", Some("pass")), ("error", None), ("slow", None)] {
        let mut out = TransformOutputs::default();
        out.candidates.push(serviceradar_telemetry_proto::Candidate {
            seasonal_disposition: "pending".into(), record_timestamp_ns: 42, kind: 1,
            inline_payload_json: serde_json::json!({"metadata":{"service_radar":{"verdict_source":"edge-spike"}},
                "unmapped":{"event_type":"ANOMALY", "anomaly":{"state":"OPEN","series_key":"cpu-a","metric_class":"cpu","seasonal_disposition":"suppress"}}}).to_string(),
            ..Default::default()
        });
        let deadline = Instant::now() + Duration::from_millis(20);
        assert_eq!(resolve(&mut out, &Window(action), 10, deadline).await.is_err(),
            matches!(action, "error" | "slow"));
        assert!(out.candidates.is_empty());
        assert_eq!(out.deferred_candidates.first().map(|c| c.seasonal_disposition.as_str()), expected);
    }
}

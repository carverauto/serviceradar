use super::{CnpgStore, TransformOutputs};
use crate::transforms::push_candidate_with_limit;
use serde_json::Value;
use std::time::Duration;

pub(super) trait Lookup {
    async fn window(&mut self, source: &str, series: &str, timestamp_ns: i64) -> Option<(String, String)>;
}

impl Lookup for Option<CnpgStore> {
    async fn window(&mut self, source: &str, series: &str, timestamp_ns: i64) -> Option<(String, String)> {
        let client = self.as_mut()?.connect().await.ok()?;
        let row = client.client().query_opt(
            "SELECT COALESCE(last_disposition, ''), COALESCE(last_status, '')
             FROM platform.seasonal_disposition_chronological_states
             WHERE source = $1 AND series_key = $2 AND expires_at > now() AT TIME ZONE 'utc'
               AND last_bucket_started_at <= (to_timestamp($3::bigint / 1000000000.0) AT TIME ZONE 'utc')
               AND last_bucket_ended_at > (to_timestamp($3::bigint / 1000000000.0) AT TIME ZONE 'utc')
             ORDER BY last_evaluated_at DESC NULLS LAST, updated_at DESC LIMIT 1",
            &[&source, &series, &timestamp_ns],
        ).await.map_err(|err| tracing::warn!(%err, "seasonal lookup failed")).ok()??;
        Some((row.get(0), row.get(1)))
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
    let verdict = attrs.get("verdict_source").or_else(|| anomaly.get("verdict_source"))
        .or_else(|| resource.get("service_radar.verdict_source"))
        .or_else(|| resource.get("serviceradar.verdict_source"))?;
    if verdict != "edge-spike" || !matches!(event_type, "anomaly" | "anomaly_detection")
        || !matches!(state, "open" | "anomaly_open" | "anomalous") {
        return None;
    }
    let class = anomaly.get("metric_class").or_else(|| attrs.get("anomaly.metric_class"))?.as_str()?;
    let source = match class.to_ascii_lowercase().as_str() {
        "cpu" | "sysmon.cpu" => "cpu_seasonal",
        "memory" | "mem" | "sysmon.memory" | "sysmon.mem" => "memory_seasonal",
        _ => return None,
    };
    let series = anomaly.get("series_key").or_else(|| attrs.get("anomaly.series_key"))?.as_str()?;
    (!series.is_empty()).then_some((source, series))
}

pub(super) fn needed(out: &TransformOutputs) -> bool {
    out.candidates.iter().chain(&out.deferred_candidates).any(|c| c.seasonal_disposition == "pending")
}

pub(super) async fn resolve(out: &mut TransformOutputs, lookup: &mut impl Lookup, limit: usize) {
    let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
    let inline = std::mem::take(&mut out.candidates);
    let deferred = std::mem::take(&mut out.deferred_candidates);
    for mut c in inline.into_iter().chain(deferred) {
        if c.seasonal_disposition == "pending" {
            let event: Value = serde_json::from_str(&c.inline_payload_json).unwrap_or_default();
            c.seasonal_disposition = "pass".into();
            if let Some((source, series)) = target(&event)
                && let Ok(Some((action, status))) = tokio::time::timeout_at(deadline,
                    lookup.window(source, series, c.record_timestamp_ns)).await
            {
                if matches!(action.as_str(), "normal" | "suppress")
                    || matches!(status.as_str(), "normal" | "suppressed") {
                    continue;
                }
                if matches!(action.as_str(), "seasonal_breach" | "breach" | "off_baseline" | "anomalous")
                    || matches!(status.as_str(), "breach" | "anomaly_open" | "anomalous" | "off_baseline") {
                    c.seasonal_disposition = "escalate".into();
                }
            }
        }
        if c.truncated_to_reference {
            out.deferred_candidates.push(c);
        } else {
            push_candidate_with_limit(out, c, limit);
        }
    }
}

#[tokio::test]
async fn current_window_overrides_spoofed_disposition_before_truncation() {
    struct Window(&'static str);
    impl Lookup for Window {
        async fn window(&mut self, source: &str, series: &str, ns: i64) -> Option<(String, String)> {
            assert_eq!((source, series, ns), ("cpu_seasonal", "cpu-a", 42));
            Some((self.0.into(), String::new()))
        }
    }
    for (action, expected) in [("normal", None), ("breach", Some("escalate")), ("unknown", Some("pass"))] {
        let mut out = TransformOutputs::default();
        out.candidates.push(serviceradar_telemetry_proto::Candidate {
            seasonal_disposition: "pending".into(), record_timestamp_ns: 42, kind: 1,
            inline_payload_json: serde_json::json!({"unmapped":{"event_type":"anomaly","verdict_source":"edge-spike",
                "anomaly":{"state":"open","series_key":"cpu-a","metric_class":"cpu","seasonal_disposition":"suppress"}}}).to_string(),
            ..Default::default()
        });
        resolve(&mut out, &mut Window(action), 10).await;
        assert!(out.candidates.is_empty());
        assert_eq!(out.deferred_candidates.first().map(|c| c.seasonal_disposition.as_str()), expected);
    }
}

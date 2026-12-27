use super::TransformOutputs;
use crate::transforms::push_candidate_with_limit;
#[cfg(test)]
use crate::transforms::seasonal_target as target;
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

pub(super) fn needed(out: &TransformOutputs) -> bool {
    out.candidates.iter().chain(&out.deferred_candidates).any(|c| c.seasonal_disposition.contains(':'))
}

pub(super) async fn resolve(out: &mut TransformOutputs, lookup: &impl Lookup, limit: usize, deadline: Instant) -> Result<(), ()> {
    let inline = std::mem::take(&mut out.candidates);
    let deferred = std::mem::take(&mut out.deferred_candidates);
    for mut c in inline.into_iter().chain(deferred) {
        if let Some((source, series)) = c.seasonal_disposition.split_once(':') {
            if Instant::now() >= deadline { return Err(()); }
            let action = tokio::time::timeout_at(deadline.into(),
                lookup.window(source, series, c.record_timestamp_ns)).await.map_err(|_| ())??;
            if action == "suppress" {
                continue;
            }
            action.clone_into(&mut c.seasonal_disposition);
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
async fn current_window_overrides_spoofed_disposition_on_references() {
    use std::time::Duration;
    struct Window(&'static str);
    impl Lookup for Window {
        async fn window(&self, source: &str, series: &str, ns: i64) -> Result<&'static str, ()> {
            assert_eq!((source, series, ns), ("cpu_seasonal", "cpu-a", 42_000));
            if self.0 == "slow" {
                tokio::time::sleep(Duration::from_millis(300)).await;
                return Ok("pass");
            }
            if self.0 == "error" { Err(()) } else { Ok(self.0) }
        }
    }
    for (action, expected) in [("suppress", None), ("escalate", Some("escalate")), ("pass", Some("pass")), ("error", None), ("slow", None)] {
        let mut out = TransformOutputs::default();
        let event = serde_json::json!({"metadata":{"service_radar":{"verdict_source":"edge-spike"}},
            "unmapped":{"event_type":"ANOMALY", "anomaly":{"state":"OPEN","series_key":"cpu-a","metric_class":"cpu","seasonal_disposition":"suppress"}}});
        let mut event = event;
        event["message"] = "example".repeat(256).into();
        event["device_uid"] = "example-device".into();
        let rule = serviceradar_rule_index::CandidateMatch {
            rule_id: "example".into(), rule_revision: 1, group_key: "global".into(),
            group_values: Default::default(), metric_violation_increment: None,
            metric_condition_details: None, recovery_match: false,
            requires_seasonal_disposition: true, rule_read_fields: vec!["device_uid".into()].into(),
        };
        use prost::Message;
        crate::transforms::emit_json(&mut out, 512, vec![rule.clone()], "event", "row", 42, &event);
        let mut pass = out.deferred_candidates.pop().unwrap();
        pass.seasonal_disposition = "pass".into();
        assert_ne!(pass.rule_read_fields_json, "{}");
        let limit = pass.encoded_len() + 2;
        crate::transforms::emit_json(&mut out, limit, vec![rule], "event", "row", 42, &event);
        assert!(needed(&out));
        assert!(out.deferred_candidates[0].inline_payload_json.is_empty());
        let deadline = Instant::now() + Duration::from_millis(20);
        assert_eq!(resolve(&mut out, &Window(action), limit, deadline).await.is_err(),
            matches!(action, "error" | "slow"));
        assert!(out.candidates.is_empty());
        assert!(out.deferred_candidates.iter().all(|c| c.encoded_len() <= limit));
        assert_eq!(out.deferred_candidates.first().map(|c| c.seasonal_disposition.as_str()), expected);
    }
}

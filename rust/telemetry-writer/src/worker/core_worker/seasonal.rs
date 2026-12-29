use super::TransformOutputs;
#[cfg(test)]
use crate::transforms::seasonal_target as target;
use std::time::Instant;

pub(super) trait Lookup {
    async fn window(
        &self,
        source: &str,
        series: &str,
        timestamp_ns: i64,
    ) -> Result<&'static str, ()>;
}

impl Lookup for async_nats::Client {
    async fn window(
        &self,
        source: &str,
        series: &str,
        timestamp_ns: i64,
    ) -> Result<&'static str, ()> {
        let request = serde_json::to_vec(&(source, series, timestamp_ns)).map_err(|_| ())?;
        let reply = self
            .request("serviceradar.telemetry_writer.seasonal", request.into())
            .await
            .map_err(|_| ())?;
        match reply.payload.as_ref() {
            b"pass" => Ok("pass"),
            b"suppress" => Ok("suppress"),
            b"escalate" => Ok("escalate"),
            _ => Err(()),
        }
    }
}

pub(super) fn needed(out: &TransformOutputs) -> bool {
    out.candidates
        .iter()
        .chain(&out.deferred_candidates)
        .any(|c| c.seasonal_disposition.contains(':'))
}

pub(super) async fn resolve(
    out: &mut TransformOutputs,
    lookup: &impl Lookup,
    deadline: Instant,
) -> Result<(), ()> {
    let order = &mut out.seasonal_order;
    order.clear();
    let (inline, deferred) = (&mut out.candidates, &mut out.deferred_candidates);
    let split = inline.len();
    order.extend(
        inline
            .iter()
            .chain(deferred.iter())
            .enumerate()
            .filter_map(|(i, c)| c.seasonal_disposition.contains(':').then_some((i, ""))),
    );
    let target = |i: usize| {
        let c = if i < split {
            &inline[i]
        } else {
            &deferred[i - split]
        };
        (c.seasonal_disposition.as_str(), c.record_timestamp_ns)
    };
    order.sort_unstable_by_key(|&(i, _)| target(i));
    for group in order.chunk_by_mut(|a, b| target(a.0) == target(b.0)) {
        let (key, ns) = target(group[0].0);
        let (source, series) = key.split_once(':').ok_or(())?;
        if Instant::now() >= deadline {
            return Err(());
        }
        let action = tokio::time::timeout_at(deadline.into(), lookup.window(source, series, ns))
            .await
            .map_err(|_| ())??;
        for (_, result) in group {
            *result = action;
        }
    }
    for (i, action) in order.drain(..) {
        let c = if i < split {
            &mut inline[i]
        } else {
            &mut deferred[i - split]
        };
        action.clone_into(&mut c.seasonal_disposition);
    }
    let mut inline = std::mem::take(inline);
    let mut deferred = std::mem::take(deferred);
    for queue in [&mut inline, &mut deferred] {
        for candidate in queue.extract_if(.., |c| c.seasonal_disposition == "suppress") {
            out.recycle_candidate(candidate);
        }
    }
    out.candidates = inline;
    out.deferred_candidates = deferred;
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
            if self.0 == "error" {
                Err(())
            } else {
                Ok(self.0)
            }
        }
    }
    for (action, expected) in [
        ("suppress", None),
        ("escalate", Some("escalate")),
        ("pass", Some("pass")),
        ("error", None),
        ("slow", None),
    ] {
        let mut out = TransformOutputs::default();
        let event = serde_json::json!({"metadata":{"service_radar":{"verdict_source":"edge-spike"}},
            "unmapped":{"event_type":"ANOMALY", "anomaly":{"state":"OPEN","series_key":"cpu-a","metric_class":"cpu","seasonal_disposition":"suppress"}}});
        let mut event = event;
        event["message"] = "example".repeat(256).into();
        event["device_uid"] = "example-device".into();
        let rule = serviceradar_rule_index::CandidateMatch {
            rule_id: "example".into(),
            rule_revision: 1,
            group_key: "global".into(),
            group_values: Default::default(),
            metric_violation_increment: None,
            metric_condition_details: None,
            recovery_match: false,
            requires_seasonal_disposition: true,
            rule_read_fields: vec!["device_uid".into(), "body".into()].into(),
        };
        use prost::Message;
        crate::transforms::emit_json(
            &mut out,
            512,
            vec![rule.clone()],
            "event",
            "row",
            42,
            &event,
        );
        let mut pass = out.deferred_candidates.pop().unwrap();
        pass.seasonal_disposition = "pass".into();
        assert_ne!(pass.rule_read_fields_json, "{}");
        let limit = pass.encoded_len() + 2;
        crate::transforms::emit_json(&mut out, limit, vec![rule], "event", "row", 42, &event);
        assert!(needed(&out));
        assert!(out.deferred_candidates[0].inline_payload_json.is_empty());
        let deadline = Instant::now() + Duration::from_millis(20);
        assert_eq!(
            resolve(&mut out, &Window(action), deadline).await.is_err(),
            matches!(action, "error" | "slow")
        );
        if matches!(action, "error" | "slow") {
            continue;
        }
        assert!(out.candidates.is_empty());
        assert!(
            out.deferred_candidates
                .iter()
                .all(|c| c.encoded_len() <= limit)
        );
        assert_eq!(
            out.deferred_candidates
                .first()
                .map(|c| c.seasonal_disposition.as_str()),
            expected
        );
    }
}

#[tokio::test]
async fn thirty_rules_share_one_lookup_only_within_each_delivery() {
    use std::cell::Cell;
    struct Count(Cell<usize>);
    impl Lookup for Count {
        async fn window(&self, source: &str, series: &str, ns: i64) -> Result<&'static str, ()> {
            assert_eq!((source, series, ns), ("cpu_seasonal", "cpu-a", 42_000));
            self.0.set(self.0.get() + 1);
            Ok("escalate")
        }
    }
    let count = Count(Cell::new(0));
    let mut out = TransformOutputs::default();
    for delivery in 1..=2 {
        out.clear();
        for i in 0..30 {
            let queue = if i < 15 {
                &mut out.candidates
            } else {
                &mut out.deferred_candidates
            };
            queue.push(serviceradar_telemetry_proto::Candidate {
                rule_id: format!("example-{i}"),
                record_timestamp_ns: 42_000,
                seasonal_disposition: "cpu_seasonal:cpu-a".into(),
                truncated_to_reference: i >= 15,
                ..Default::default()
            });
        }
        resolve(
            &mut out,
            &count,
            Instant::now() + std::time::Duration::from_secs(1),
        )
        .await
        .unwrap();
        assert_eq!(count.0.get(), delivery);
        assert_eq!(
            (out.candidates.len(), out.deferred_candidates.len()),
            (15, 15)
        );
        assert!(
            out.candidates
                .iter()
                .chain(&out.deferred_candidates)
                .all(|c| c.seasonal_disposition == "escalate")
        );
    }
}

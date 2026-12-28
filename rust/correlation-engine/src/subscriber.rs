//! Live state-change subscriber (task 1.2b, feed 3).
//!
//! Best-effort, ephemeral **core NATS** subscription to `signals.state.>`: it
//! applies `StateChangePublisher` deltas to the shared `Context` between
//! `EmbeddedSrql` refreshes. Durability/correctness comes from the hydrator's
//! periodic full re-snapshot — a missed live message is reconciled on the next
//! snapshot — so the feed needs no JetStream stream/consumer/ack machinery for
//! V1 (that is a Phase-2 reactivity/scale concern).

use std::sync::Arc;

use async_nats::Client;
use futures::StreamExt;
use tokio::sync::RwLock;
use tokio::task::JoinHandle;
use tracing::{debug, info, warn};

use crate::delta::{apply_delta, parse_state_change};
use crate::domain_model::Context;
use crate::signal_evidence::{SignalEvidence, apply_signal_evidence, parse_prediction_signal};

/// Wildcard subject for all app-level state-change tables.
const STATE_SUBJECT: &str = "signals.state.>";
/// Wildcard subject for anomaly/capacity findings emitted by core-elx.
const PREDICTION_SUBJECT: &str = "signals.analytics.predictions.>";

/// Spawn the live state-change subscriber as a background task. The task runs
/// until the NATS subscription ends; failures are logged, never propagated.
pub fn spawn(client: Client, ctx: Arc<RwLock<Context>>) -> JoinHandle<()> {
    tokio::spawn(async move {
        if let Err(err) = run(client, ctx).await {
            warn!(error = %err, "state-change subscriber stopped");
        }
    })
}

async fn run(client: Client, ctx: Arc<RwLock<Context>>) -> anyhow::Result<()> {
    let mut state_subscription = client
        .subscribe(STATE_SUBJECT)
        .await
        .map_err(|e| anyhow::anyhow!("subscribe to {STATE_SUBJECT}: {e}"))?;

    let mut prediction_subscription = client
        .subscribe(PREDICTION_SUBJECT)
        .await
        .map_err(|e| anyhow::anyhow!("subscribe to {PREDICTION_SUBJECT}: {e}"))?;

    info!(
        subject = STATE_SUBJECT,
        "subscribed to live state-change feed"
    );

    info!(
        subject = PREDICTION_SUBJECT,
        "subscribed to live prediction-signal feed"
    );

    loop {
        tokio::select! {
            message = state_subscription.next() => {
                let Some(message) = message else { break; };
                handle_state_message(&ctx, message).await;
            }
            message = prediction_subscription.next() => {
                let Some(message) = message else { break; };
                handle_prediction_signal_message(&ctx, message).await;
            }
        }
    }

    Ok(())
}

async fn handle_state_message(ctx: &Arc<RwLock<Context>>, message: async_nats::Message) {
    match serde_json::from_slice::<serde_json::Value>(&message.payload) {
        Ok(envelope) => {
            if let Some(delta) = parse_state_change(&envelope) {
                let applied = {
                    let mut guard = ctx.write().await;
                    apply_delta(&mut guard, &delta)
                };
                debug!(
                    table = %delta.table,
                    entity = %delta.entity_uid,
                    field = %delta.field,
                    applied,
                    "applied state-change delta"
                );
            }
        }
        Err(e) => {
            warn!(error = %e, subject = %message.subject, "undecodable state-change envelope")
        }
    }
}

async fn handle_prediction_signal_message(
    ctx: &Arc<RwLock<Context>>,
    message: async_nats::Message,
) {
    match decode_prediction(&message.subject, &message.payload) {
        Ok(Some(evidence)) => {
            let applied = {
                let mut guard = ctx.write().await;
                apply_signal_evidence(&mut guard, &evidence)
            };
            debug!(
                rule = %evidence.rule_id,
                entity = %evidence.entity_uid,
                applied,
                "applied prediction-signal evidence"
            );
        }
        Ok(None) => {}
        Err(e) => {
            warn!(error = %e, subject = %message.subject, "undecodable prediction-signal envelope")
        }
    }
}

/// The edge publisher sends a typed OTLP KeyValueList. Other prediction
/// subjects carry Core's control envelopes. Never retry a failed edge decode
/// with another codec.
pub fn decode_prediction(subject: &str, payload: &[u8]) -> anyhow::Result<Option<SignalEvidence>> {
    let tail = subject
        .strip_prefix("signals.analytics.predictions.")
        .ok_or_else(|| anyhow::anyhow!("unexpected prediction subject"))?;
    let tail =
        if let Some((block, suffix)) = tail.strip_prefix("v1.b").and_then(|s| s.split_once('.')) {
            anyhow::ensure!(
                block.len() == 3
                    && block.bytes().all(|b| b.is_ascii_digit())
                    && block.parse::<u16>()? < 128,
                "invalid prediction partition"
            );
            suffix
        } else {
            tail
        };
    let envelope = if let Some(key) = tail.strip_prefix("edge.") {
        anyhow::ensure!(
            !key.is_empty() && payload.first() == Some(&0x0a),
            "missing edge prediction fields"
        );
        addon_sdk::ocsf::decode(payload)?
    } else {
        serde_json::from_slice(payload)?
    };
    Ok(parse_prediction_signal(&envelope))
}

#[cfg(test)]
mod tests {
    use super::*;
    use hegel::{TestCase, generators as gs};
    use serde_json::json;

    fn prediction(status: &str, ts: i64, source: &str) -> Vec<u8> {
        let envelope = json!({
            "signal_type": "prediction", "event_type": "anomaly", "status":status,
            "device_uid": "device-example", "verdict_source":source,
            "finding_info":{"uid":"example-finding"},
            "anomaly":{"observed_at_unix_nano":ts},
        });
        addon_sdk::ocsf::encode(envelope.as_object().unwrap().clone())
    }

    #[hegel::test]
    fn edge_findings_open_update_and_clear_one_rule(tc: TestCase) {
        let block = tc.draw(gs::integers::<u8>().max_value(127));
        let ns = 1_800_000_000_000_999_999_i64 + i64::from(tc.draw(gs::integers::<u32>()));
        let partitioned = format!("signals.analytics.predictions.v1.b{block:03}.edge.example");
        for source in ["edge-spike", "edge-drift"] {
            let mut ctx = Context::default();
            for (i, status) in ["open", "update", "clear"].into_iter().enumerate() {
                let subject = if i == 0 {
                    "signals.analytics.predictions.edge.example"
                } else {
                    &partitioned
                };
                let time = ns + i as i64 * 1_000_000;
                let payload = prediction(status, time, source);
                let evidence = decode_prediction(subject, &payload).unwrap().unwrap();
                assert_eq!(evidence.rule_id, "correlation:anomaly:example-finding");
                assert_eq!(evidence.entity_uid, "device-example");
                assert_eq!(evidence.last_updated_unix_ms, time / 1_000_000);
                assert_eq!(evidence.condition_met, i != 2);
                apply_signal_evidence(&mut ctx, &evidence);
                assert!(!apply_signal_evidence(&mut ctx, &evidence));
                assert_eq!(ctx.operator_rules.len(), usize::from(i != 2));
                if i != 2 {
                    assert_eq!(ctx.operator_rules[0].last_updated_unix_ms, time / 1_000_000);
                }
            }
        }
    }

    #[test]
    fn subject_selects_the_codec_and_invalid_frames_are_rejected() {
        let edge = "signals.analytics.predictions.edge.example";
        let control = "signals.analytics.predictions.capacity";
        let payload = br#"{"signal_type":"prediction","event_type":"capacity_forecast","device_id":"device-example"}"#;
        assert!(decode_prediction(control, payload).unwrap().is_some());
        for bad in [payload.as_slice(), &[], &[10, 5, 1]] {
            assert!(decode_prediction(edge, bad).is_err());
        }
        let binary = prediction("open", 1_000_000, "edge-spike");
        assert!(decode_prediction(control, &binary).is_err());
        for block in ["128", "01", "1a0"] {
            let subject = format!("signals.analytics.predictions.v1.b{block}.edge.example");
            assert!(decode_prediction(&subject, &binary).is_err());
        }
    }
}

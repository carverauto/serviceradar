// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Issue #7836: Live 2-Node NATS Hub + Edge Leaf Outage & Recovery E2E test.
//!
//! Spawns two real `nats-server` processes:
//! - **Hub**: default JetStream domain, `leafnodes` listener on ephemeral port
//!   enforcing the production `ManagedComponentNatsPermissions` leaf allowlist
//!   (`$JS.edge_...API.>`, `$JS.FC.>`, `$JS.ACK.>`, `_INBOX.>`,
//!   `serviceradar.control.>`) and raw-telemetry denies, and a hub `events`
//!   stream sourcing the leaf's `events` stream via
//!   `$JS.edge_00000000000040008000000000000001.API`.
//! - **Leaf**: unique JetStream domain `edge_00000000000040008000000000000001`,
//!   `leafnodes.remotes` authenticating to the hub with `deny_exports`
//!   enforcing **One Path** (`logs.>`, `otel.>`, `flows.raw.>`, `traps.snmp.>`,
//!   `arancini.>`, `events.>`, `metrics.>`), and a local `events` stream
//!   capturing `logs.>`.
//!
//! Verifies:
//! 1. Link UP: 5 synthetic JSON log batches published to leaf arrive on hub
//!    EXACTLY ONCE with `Nats-Stream-Source` set; direct plain-NATS subscriber
//!    on hub for `logs.>` receives ZERO messages (One Path!).
//! 2. Link DOWN: leaf restarted pointing to an unreachable port (preserving its
//!    JetStream store dir & domain) accepts 10 more batches locally while hub
//!    still has only 5.
//! 3. Reconnect: leaf restarted connected back to hub; hub `source` drains to
//!    `lag == 0` with all 15 messages in exact leaf order and zero duplicates.
//! 4. All 15 consumed via `jetstream-pull` -> `telemetry-writer`
//!    `dispatch_dataset(DatasetId::Logs, ...)` -> `TableRowSink` CSV bytes ->
//!    fake StarRocks Stream Load server, asserting all 15 transformed rows
//!    stored exactly once with their ORIGINAL event timestamps.

mod cluster;
mod traps;
#[allow(dead_code)]
#[path = "../../fixtures/wire.rs"]
mod wire;

use std::collections::HashSet;
use std::fs;
use std::time::{Duration, Instant};

use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::stream::{self, External, Source};
use futures::StreamExt;
use jetstream_pull::{BindOnlyConsumer, PullConfig};
use serviceradar_starrocks_load::{
    LoadBodyBuilder, LoadFormat, LoadOptions, LoadOutcome, StreamLoadClient, StreamLoadConfig,
};
use serviceradar_telemetry_writer::arena::{
    CSV_COLUMN_SEP, CSV_ROW_DELIM, ScratchArena, SinkFormat, TableRowSink,
};
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::ids::extract_leaf_source_header;
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
};
use snapshot_client::SnapshotRegistry;

use cluster::{
    EDGE_DOMAIN, SYNTHETIC_TS_MICROS, UNREACHABLE_PORT, expected_timestamp_str, nats_server_bin,
    publish_to_leaf, spawn_and_connect, start_recording_starrocks, synthetic_batch,
    write_hub_config, write_leaf_config,
};

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn leaf_to_hub_outage_and_recovery_one_path_no_duplicates() {
    let bin = nats_server_bin();

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let hub_store = root.join("hub-js");
    let leaf_store = root.join("leaf-js");
    fs::create_dir_all(&hub_store).unwrap();
    fs::create_dir_all(&leaf_store).unwrap();

    let hub_cfg = root.join("hub.conf");
    write_hub_config(&hub_cfg, &hub_store);

    let (_hub_proc, hub_client, _hub_client_port, hub_leaf_port) =
        spawn_and_connect(&bin, &hub_cfg, &root.join("hub"), true).await;
    let hub_leaf_port = hub_leaf_port.expect("hub must report leafnode listen port");
    let hub_js = async_nats::jetstream::new(hub_client.clone());

    let leaf_cfg = root.join("leaf.conf");
    write_leaf_config(&leaf_cfg, hub_leaf_port, &leaf_store);

    // Subscribe directly on hub to verify One Path denies, allowlist blocks
    // unlisted subjects, and allowed control subjects still cross.
    let mut direct_hub_sub = hub_client.subscribe("logs.>").await.unwrap();
    let mut unlisted_hub_sub = hub_client.subscribe("unlisted.edge.>").await.unwrap();
    let mut control_hub_sub = hub_client
        .subscribe("serviceradar.control.>")
        .await
        .unwrap();
    hub_client.flush().await.unwrap();

    let (leaf_proc, leaf_client, _leaf_port, _) =
        spawn_and_connect(&bin, &leaf_cfg, &root.join("leaf-up"), false).await;
    let leaf_js = async_nats::jetstream::with_domain(leaf_client.clone(), EDGE_DOMAIN);

    // Local `events` stream on leaf captures `logs.>`.
    leaf_js
        .create_stream(stream::Config {
            name: "events".to_owned(),
            subjects: vec!["logs.>".to_owned()],
            ..Default::default()
        })
        .await
        .unwrap();

    // Hub `events` stream sources from leaf's JetStream domain via external API.
    let mut hub_stream = hub_js
        .create_stream(stream::Config {
            name: "events".to_owned(),
            subjects: vec![],
            sources: Some(vec![Source {
                name: "events".to_owned(),
                external: Some(External {
                    api_prefix: format!("$JS.{EDGE_DOMAIN}.API"),
                    delivery_prefix: None,
                }),
                ..Default::default()
            }]),
            ..Default::default()
        })
        .await
        .unwrap();

    hub_stream
        .create_consumer(consumer::pull::Config {
            durable_name: Some("writer-hub-events".to_owned()),
            ack_policy: AckPolicy::Explicit,
            ack_wait: Duration::from_secs(30),
            max_deliver: -1,
            ..Default::default()
        })
        .await
        .unwrap();

    // -----------------------------------------------------------------------
    // Phase 1: Link UP — publish 5 batches to leaf
    // -----------------------------------------------------------------------
    let mut expected_batches = Vec::with_capacity(15);
    for seq in 1..=5u64 {
        let batch = synthetic_batch(seq);
        publish_to_leaf(&leaf_js, &batch, seq).await;
        expected_batches.push(batch);
    }

    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let info = hub_stream.info().await.unwrap();
        if info.state.messages == 5 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "hub did not source initial 5 messages; got {}",
            info.state.messages
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    // Confirm One Path: plain-NATS `logs.>` never crossed leafnode link to hub.
    assert!(
        tokio::time::timeout(Duration::from_millis(200), direct_hub_sub.next())
            .await
            .is_err(),
        "One Path violation: plain-NATS publish leaked directly onto hub `logs.>`"
    );

    // Confirm hub leaf allowlist blocks unlisted subjects while allowing control.
    leaf_client
        .publish("unlisted.edge.probe", "blocked".into())
        .await
        .unwrap();
    leaf_client
        .publish("serviceradar.control.probe", "allowed".into())
        .await
        .unwrap();
    leaf_client.flush().await.unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(200), unlisted_hub_sub.next())
            .await
            .is_err(),
        "leaf allowlist violation: unlisted subject crossed to hub"
    );
    let control_msg = tokio::time::timeout(Duration::from_secs(5), control_hub_sub.next())
        .await
        .expect("allowed serviceradar.control.> subject timed out crossing to hub")
        .expect("control subscription closed unexpectedly");
    assert_eq!(control_msg.subject.as_str(), "serviceradar.control.probe");
    assert_eq!(control_msg.payload.as_ref(), b"allowed");

    // -----------------------------------------------------------------------
    // Phase 2: Disconnect leaf from hub — publish 10 more batches locally
    // -----------------------------------------------------------------------
    drop(leaf_client);
    drop(leaf_proc);

    let leaf_down_cfg = root.join("leaf-down.conf");
    write_leaf_config(&leaf_down_cfg, UNREACHABLE_PORT, &leaf_store);
    let (leaf_down_proc, leaf_down_client, _, _) =
        spawn_and_connect(&bin, &leaf_down_cfg, &root.join("leaf-down"), false).await;
    let leaf_down_js = async_nats::jetstream::with_domain(leaf_down_client.clone(), EDGE_DOMAIN);

    for seq in 6..=15u64 {
        let batch = synthetic_batch(seq);
        publish_to_leaf(&leaf_down_js, &batch, seq).await;
        expected_batches.push(batch);
    }

    tokio::time::sleep(Duration::from_millis(250)).await;
    let hub_mid = hub_stream.info().await.unwrap();
    assert_eq!(
        hub_mid.state.messages, 5,
        "hub must still have only 5 messages while leaf is disconnected"
    );

    // -----------------------------------------------------------------------
    // Phase 3: Reconnect leaf to hub — wait for lag == 0 and 15 messages
    // -----------------------------------------------------------------------
    drop(leaf_down_client);
    drop(leaf_down_proc);

    let (_leaf_back_proc, _leaf_back_client, _, _) =
        spawn_and_connect(&bin, &leaf_cfg, &root.join("leaf-back"), false).await;

    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let info = hub_stream.info().await.unwrap();
        let lag = info.sources.first().map(|src| src.lag).unwrap_or(u64::MAX);
        if info.state.messages == 15 && lag == 0 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "hub did not drain leaf backlog: messages={} lag={lag}",
            info.state.messages
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    // -----------------------------------------------------------------------
    // Phase 4: Consume all 15 via jetstream-pull -> transform -> fake StarRocks
    // -----------------------------------------------------------------------
    let sr = start_recording_starrocks().await;
    let sr_client =
        StreamLoadClient::new(StreamLoadConfig::new(&sr.url, "serviceradar", "root", "")).unwrap();

    let cfg = PullConfig {
        max_messages: 32,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(hub_js.clone(), "events", "writer-hub-events", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();
    session.pull(32, 1024 * 1024).await.unwrap();

    let snapshots = SnapshotRegistry::new();
    let mut arena = ScratchArena::with_defaults();
    let mut sinks: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 64 * 1024, 128))
        .collect();
    let mut outputs = TransformOutputs::with_capacity(64);
    let csv_format = LoadFormat::Csv {
        column_separator: char::from(CSV_COLUMN_SEP).to_string(),
        row_delimiter: char::from(CSV_ROW_DELIM).to_string(),
    };
    let mut body_builder = LoadBodyBuilder::new("logs", "logs", csv_format, 16 * 1024);
    let mut ack_batcher = session.create_ack_batcher();

    for (i, expected_batch) in expected_batches.iter().enumerate().take(15) {
        let pulled = session
            .next_message_timeout(Duration::from_secs(3))
            .await
            .unwrap()
            .expect("expected sourced message on hub");

        // Verify Nats-Stream-Source header is preserved by JetStream source.
        let hdr_pairs: Vec<(String, String)> = pulled
            .message
            .headers
            .as_ref()
            .map(|h| {
                h.iter()
                    .flat_map(|(k, vals)| {
                        vals.iter()
                            .map(move |v| (k.to_string(), v.as_str().to_owned()))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let hdr_refs: Vec<(&str, &str)> = hdr_pairs
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let leaf_src = extract_leaf_source_header(hdr_refs)
            .expect("sourced message must carry Nats-Stream-Source header");
        assert_eq!(leaf_src.stream, "events");

        assert_eq!(pulled.message.subject.as_str(), "logs.normalized.syslog");
        assert_eq!(
            pulled.message.payload.as_ref(),
            expected_batch.encode(),
            "out-of-order or mutated payload at index {i}"
        );
        let schema = hdr_pairs
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case("Sr-Log-Schema"))
            .map(|(_, v)| v.as_str());
        assert_eq!(schema, Some("otlp-normalized-v1"));

        let nats_msg_id = hdr_pairs
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("Nats-Msg-Id"))
            .map(|(_, v)| v.as_str());

        let view = MessageView {
            subject: pulled.message.subject.as_str(),
            payload: &pulled.message.payload,
            nats_msg_id,
            stream: "events",
            stream_seq: (i + 1) as u64,
            ingest_identity: "edge-agent-01",
            ingest_agent_id: "edge-agent-01",
            ingest_partition: "default",
            log_schema: schema,
            content_type: None,
            otlp_signal: None,
            leaf_source: Some(leaf_src),
            late_admission_grant: None,
            edge_transport_provenance: None,
            reply_to: None,
            ruleset_id: None,
            received_at_us: SYNTHETIC_TS_MICROS + 999_000_000,
        };
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: true,
            msg_idx: (i + 1) as u32,
        };
        let outcome = dispatch_dataset(
            DatasetId::Logs,
            &view,
            &ctx,
            &mut arena,
            &mut sinks,
            &mut outputs,
        )
        .unwrap();
        assert_eq!(
            outcome,
            TransformOutcome::Stored,
            "expected Logs transform to store message index {i}"
        );

        let logs_sink = &sinks[TableId::Logs.index()];
        assert_eq!(
            logs_sink.row_count(),
            1,
            "expected 1 transformed CSV row for message index {i}"
        );
        body_builder.push_raw(logs_sink.bytes(), logs_sink.row_count());

        for s in &mut sinks {
            if !s.is_empty() {
                s.clear_reuse();
            }
        }
        outputs.clear();
        arena.reset_scratch();

        session.mark_settled(&pulled.handle);
        ack_batcher.queue_ack(pulled.handle);
    }

    let body = body_builder.finish().unwrap();
    let outcome = sr_client
        .load("logs", &body, &LoadOptions::default())
        .await
        .unwrap();
    assert!(matches!(
        outcome,
        LoadOutcome::Committed {
            loaded_rows: 15,
            ..
        }
    ));
    ack_batcher.flush().await.unwrap();

    let stored = sr.stored_rows.lock().unwrap();
    assert_eq!(stored.len(), 15, "all 15 rows must be stored exactly once");
    let mut seen_ids = HashSet::new();
    for (row, expected) in stored.iter().zip(expected_batches.iter()) {
        assert!(
            seen_ids.insert(row.id.clone()),
            "duplicate transformed row id detected: {}",
            row.id
        );
        assert_eq!(
            row.timestamp,
            expected_timestamp_str(expected.timestamp / 1_000),
            "transformed row must preserve original event timestamp from before outage"
        );
        assert_eq!(row.service_name, expected.service_name);
        assert_eq!(row.body, expected.body);
    }
}

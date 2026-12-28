use super::*;
use payloads::build_flow_batch_payload;

#[test]
fn batched_enriched_flows_zero_alloc_1000_iters() {
    const FLOWS_PER_BATCH: usize = 4;
    let snapshots = build_synthetic_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut csv_sinks = prealloc_sinks(SinkFormat::StarRocksCsv);
    let mut outputs = TransformOutputs::with_capacity(256);
    let mut csv_coalescers: Vec<TableCoalescer> = TableId::ALL
        .iter()
        .map(|&t| {
            TableCoalescer::with_capacity(
                t,
                SinkFormat::StarRocksCsv,
                DEFAULT_COALESCER_BYTES * 4,
                256,
            )
        })
        .collect();
    let batches: Vec<Vec<u8>> = (0..=HOTPATH_ITERATIONS)
        .map(|iter| {
            let frames: Vec<Vec<u8>> = (0..FLOWS_PER_BATCH)
                .map(|j| build_flow_message_payload((iter * FLOWS_PER_BATCH + j) as u64))
                .collect();
            build_flow_batch_payload(&frames)
        })
        .collect();
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    fn mk_msg(payload: &[u8], seq: u64) -> MessageView<'_> {
        MessageView {
            subject: "flows.raw.netflow",
            payload,
            nats_msg_id: None,
            stream: "FLOWS",
            stream_seq: seq,
            ingest_identity: "agent-example-01",
            ingest_agent_id: "agent-example-01",
            ingest_partition: "default",
            log_schema: None,
            content_type: Some(
                serviceradar_telemetry_writer::transforms::flows::FLOW_BATCH_CONTENT_TYPE,
            ),
            otlp_signal: None,
            leaf_source: None,
            late_admission_grant: None,
            edge_transport_provenance: None,
            reply_to: None,
            ruleset_id: None,
            received_at_us: SYNTHETIC_TS_MICROS + seq as i64,
        }
    }

    // Warm-up pass populates snapshot caches, pools, and sink/coalescer buffers.
    let now = Instant::now();
    let out = dispatch_dataset(
        DatasetId::Flows,
        &mk_msg(&batches[0], 1),
        &ctx,
        &mut arena,
        &mut csv_sinks,
        &mut outputs,
    )
    .expect("warm-up batch dispatch");
    assert_eq!(out, TransformOutcome::Stored);
    let flow_sink = csv_sinks
        .iter()
        .find(|s| s.table() == TableId::OcsfNetworkActivity)
        .unwrap();
    let csv_text = std::str::from_utf8(flow_sink.bytes()).unwrap();
    assert!(csv_text.contains("example-transit"));
    assert!(csv_text.contains(r#"["lab","synthetic"]"#));
    let mut seen = serviceradar_telemetry_writer::transforms::PendingSeenKeys::default();
    let warmup_keys = outputs.pending_seen_keys.len() as u32;
    let tables = handoff_sinks_to_coalescers(
        DatasetId::Flows,
        0,
        &mut csv_sinks,
        &mut csv_coalescers,
        &mut outputs,
        now,
    );
    assert!(tables > 0);
    seen.stage(0, warmup_keys, &mut outputs.pending_seen_keys);
    for _ in 0..warmup_keys {
        seen.ack(0);
    }
    for c in &mut csv_coalescers {
        c.clear_reuse();
    }
    outputs.clear();
    arena.reset_scratch();

    let total_rows = sealed(|| {
        let mut flows_total = 0usize;
        for iter in 0..HOTPATH_ITERATIONS {
            let msg_idx = iter as u32;
            let msg = mk_msg(&batches[iter + 1], (iter + 2) as u64);
            let outcome = dispatch_dataset(
                DatasetId::Flows,
                &msg,
                &ctx,
                &mut arena,
                &mut csv_sinks,
                &mut outputs,
            )
            .unwrap();
            assert_eq!(outcome, TransformOutcome::Stored);
            let key_count = outputs.pending_seen_keys.len() as u32;
            handoff_sinks_to_coalescers(
                DatasetId::Flows,
                msg_idx,
                &mut csv_sinks,
                &mut csv_coalescers,
                &mut outputs,
                now,
            );
            seen.stage(msg_idx, key_count, &mut outputs.pending_seen_keys);
            for _ in 0..key_count {
                seen.ack(msg_idx);
            }
            for c in &mut csv_coalescers {
                if c.table() == TableId::OcsfNetworkActivity {
                    flows_total += c.row_count();
                }
                c.clear_reuse();
            }
            outputs.clear();
            arena.reset_scratch();
        }
        flows_total
    });
    assert_eq!(total_rows, FLOWS_PER_BATCH * HOTPATH_ITERATIONS);
}

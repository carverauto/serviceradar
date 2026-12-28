use super::*;
use snapshot_client::SnapshotRegistry;

#[test]
fn arancini_to_routing_and_ocsf_steady_state_zero_alloc() {
    let snapshots = SnapshotRegistry::new();
    let payloads = [bmp_fixture::route(true), bmp_fixture::route(false)];
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::with_capacity(1);
    for format in [SinkFormat::StarRocksCsv, SinkFormat::CnpgBinaryCopy] {
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: matches!(format, SinkFormat::StarRocksCsv),
            msg_idx: 0,
        };
        let mut sinks = [TableId::BmpRoutingEvents, TableId::Events]
            .map(|table| TableRowSink::new(table, format, 64 * 1024, 4));
        let mut process = |idx: usize| {
            let msg = MessageView {
                subject: "arancini.updates.router.64496.ipv4",
                payload: &payloads[idx % 2],
                stream: "EVENTS",
                stream_seq: idx as u64 + 1,
                ingest_identity: "example",
                ingest_agent_id: "",
                ingest_partition: "default",
                nats_msg_id: None,
                log_schema: None,
                content_type: None,
                otlp_signal: None,
                leaf_source: None,
                late_admission_grant: None,
                edge_transport_provenance: None,
                reply_to: None,
                ruleset_id: None,
                received_at_us: SYNTHETIC_TS_MICROS,
            };
            let outcome = dispatch_dataset(
                DatasetId::AnalyticsSignals,
                &msg,
                &ctx,
                &mut arena,
                &mut sinks,
                &mut outputs,
            )
            .unwrap();
            assert_eq!(outcome, TransformOutcome::Stored);
            for sink in &mut sinks {
                assert_eq!(black_box(sink.row_count()), 1);
                sink.clear_reuse();
            }
            outputs.clear();
            arena.reset_scratch();
        };
        process(0);
        process(1);
        sealed(|| {
            for idx in 0..HOTPATH_ITERATIONS {
                process(idx);
            }
        });
    }
}

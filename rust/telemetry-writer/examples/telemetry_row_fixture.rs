// Licensed under the Apache License, Version 2.0
//! Test-only port for Core's rollback sandbox. Accept one packet from
//! the inline JetStream publisher, run the writer, return one table batch.
//! There is no connection to a database or a broker in this executable.

use anyhow::{Context, Result, bail, ensure};
use serviceradar_cnpg_copy::{PG_BINARY_COPY_HEADER, PG_BINARY_COPY_TRAILER};
use serviceradar_telemetry_writer::{
    arena::{ScratchArena, SinkFormat, TableRowSink},
    tables::{DatasetId, TableId},
    transforms::{
        MessageView, TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
    },
    worker::routing::BINDINGS,
};
use snapshot_client::SnapshotRegistry;
use std::io::{Read, Write};

// The port uses packet: 4. Each variable-length header field has a u32
// byte count. The remaining bytes are the unmodified subject payload.
fn field<'a>(input: &mut &'a [u8]) -> Result<&'a str> {
    let mut len = [0; 4];
    input.read_exact(&mut len)?;
    let (field, tail) = input
        .split_at_checked(u32::from_be_bytes(len) as usize)
        .context("short port field")?;
    *input = tail;
    Ok(std::str::from_utf8(field)?)
}

fn put_field(out: &mut Vec<u8>, field: &str) -> Result<()> {
    out.extend_from_slice(&u32::try_from(field.len())?.to_be_bytes());
    out.extend_from_slice(field.as_bytes());
    Ok(())
}

fn encode(mut input: &[u8]) -> Result<Vec<u8>> {
    let (&mode, tail) = input.split_first().context("missing backend")?;
    input = tail;
    let format = match mode {
        0 => SinkFormat::CnpgBinaryCopy,
        1 => SinkFormat::StarRocksCsv,
        _ => bail!("unknown sink format"),
    };
    let mut time = [0u8; 8];
    input.read_exact(&mut time)?;
    let received_at_us = i64::from_be_bytes(time);
    let consumer = field(&mut input)?;
    let subject = field(&mut input)?;
    let id = field(&mut input)?;
    let rules = field(&mut input)?.as_bytes();
    let snapshots = SnapshotRegistry::new();
    if !rules.is_empty() {
        let manifest = snapshot_client::SnapshotManifest {
            name: "rule_set".to_owned(),
            version: 1,
            sha256: snapshot_client::sha256_hex(rules),
            published_at_ns: received_at_us * 1000,
            storage: snapshot_client::SnapshotStorage::Kv {
                bucket: "TEST".to_owned(),
                key: "rule_set".to_owned(),
            },
        };
        snapshots.apply_snapshot_bytes(&manifest, rules)?;
    }
    let binding = BINDINGS
        .iter()
        .find(|b| b.consumer == consumer)
        .context("unknown durable")?;
    let table = match binding.dataset {
        DatasetId::Events => TableId::Events,
        DatasetId::Metrics => TableId::TimeseriesMetrics,
        _ => bail!("unsupported test dataset"),
    };
    let msg = MessageView {
        subject,
        payload: input,
        nats_msg_id: (!id.is_empty()).then_some(id),
        stream: binding.stream,
        stream_seq: 1,
        ingest_identity: "",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us,
    };
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: format == SinkFormat::StarRocksCsv,
        msg_idx: 0,
    };
    let mut sink = TableRowSink::new(table, format, 8192, 16);
    let mut outputs = TransformOutputs::with_capacity(16);
    outputs.processing_time_us = Some(received_at_us);
    let outcome = dispatch_dataset(
        binding.dataset,
        &msg,
        &ctx,
        &mut ScratchArena::with_defaults(),
        std::slice::from_mut(&mut sink),
        &mut outputs,
    )?;
    if let TransformOutcome::DeadLetter { reason, .. } = &outcome {
        bail!("telemetry rejected by writer: {reason}");
    }
    ensure!(
        outcome == TransformOutcome::Stored && sink.row_count() > 0,
        "no stored rows"
    );

    // Only table metadata from the writer, never message fields, is used
    // to identify columns. Ecto owns the connection and transaction.
    let mut out = Vec::with_capacity(512 + sink.bytes().len());
    out.push(mode);
    out.extend_from_slice(&u32::try_from(sink.row_count())?.to_be_bytes());
    // Expose writer output separately from persistence. The test controls
    // whether to exercise the Core alert engine with the stored sample.
    let mut candidates = Vec::new();
    for c in outputs
        .candidates
        .iter()
        .chain(&outputs.deferred_candidates)
    {
        put_field(&mut candidates, &c.rule_id)?;
        candidates.extend_from_slice(&c.record_timestamp_ns.to_be_bytes());
        candidates.extend_from_slice(&c.metric_violation_increment.to_be_bytes());
    }
    out.extend_from_slice(&u32::try_from(candidates.len())?.to_be_bytes());
    out.extend_from_slice(&candidates);
    match format {
        SinkFormat::StarRocksNdJson => bail!("unsupported fixture format"),
        SinkFormat::CnpgBinaryCopy => {
            let spec = table.cnpg_copy_spec().context("missing COPY plan")?;
            spec.validate()?;
            put_field(&mut out, &spec.table)?;
            put_field(&mut out, &spec.quoted_columns())?;
            out.extend_from_slice(&PG_BINARY_COPY_HEADER);
            out.extend_from_slice(sink.bytes());
            out.extend_from_slice(&PG_BINARY_COPY_TRAILER);
        }
        SinkFormat::StarRocksCsv => {
            put_field(&mut out, table.starrocks_table_name())?;
            put_field(&mut out, &table.starrocks_columns().join(","))?;
            out.extend_from_slice(sink.bytes());
        }
    }
    Ok(out)
}

fn main() -> Result<()> {
    let mut reader = std::io::stdin().lock();
    let mut len = [0u8; 4];
    reader.read_exact(&mut len)?;
    let len = u32::from_be_bytes(len) as usize;
    ensure!(len <= 32 * 1024 * 1024, "test packet too large");
    let mut input = vec![0; len];
    reader.read_exact(&mut input)?;
    let result = encode(&input)?;
    let mut writer = std::io::stdout().lock();
    writer.write_all(&u32::try_from(result.len())?.to_be_bytes())?;
    writer.write_all(&result)?;
    writer.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use hegel::{TestCase, generators as gs};
    use prost::Message;
    use serviceradar_metric_proto::{Metric, MetricBatch, MetricPoint, MetricResource};
    use serviceradar_telemetry_writer::arena::{CSV_COLUMN_SEP, CSV_ROW_DELIM};

    fn packet(mode: u8, payload: &[u8]) -> Vec<u8> {
        let mut packet = vec![mode];
        packet.extend(1_750_000_000_000_000i64.to_be_bytes());
        for part in ["METRICS", "metrics.example", "sample", ""] {
            packet.extend((part.len() as u32).to_be_bytes());
            packet.extend(part.as_bytes());
        }
        packet.extend(payload);
        packet
    }

    #[hegel::test]
    fn metric_frames_preserve_row_counts_and_values(tc: TestCase) {
        let warehouse = tc.draw(gs::booleans());
        let mode = u8::from(warehouse);
        let values = tc.draw(gs::vecs(gs::integers::<u16>()).min_size(1).max_size(8));
        let mut metrics = Vec::new();
        for (i, value) in values.iter().enumerate() {
            metrics.push(Metric {
                name: format!("sample_{i}"),
                metric_type: "gauge".into(),
                points: vec![MetricPoint {
                    value: f64::from(*value) + 0.5,
                    ..Default::default()
                }],
                ..Default::default()
            });
        }
        let body = MetricBatch {
            schema_version: "serviceradar.metric.v1".into(),
            resource: Some(MetricResource {
                agent_id: "agent-example".into(),
                host_ip: "192.0.2.1".into(),
                ..Default::default()
            }),
            metrics,
            ..Default::default()
        }
        .encode_to_vec();
        let response = encode(&packet(mode, &body)).unwrap();
        assert_eq!(response[0], mode);
        assert_eq!(
            u32::from_be_bytes(response[1..5].try_into().unwrap()) as usize,
            values.len()
        );
        assert_eq!(&response[5..9], &[0; 4]);
        let mut raw = &response[9..];
        let table = field(&mut raw).unwrap();
        let columns = field(&mut raw).unwrap();
        let col = columns
            .split(',')
            .position(|c| c.trim().trim_matches('"') == "value")
            .unwrap();
        if warehouse {
            assert_eq!(table, TableId::TimeseriesMetrics.starrocks_table_name());
            let rows: Vec<_> = raw
                .strip_suffix(&[CSV_ROW_DELIM])
                .unwrap()
                .split(|&b| b == CSV_ROW_DELIM)
                .collect();
            assert_eq!(rows.len(), values.len());
            for (row, expected) in rows.iter().zip(values) {
                let cell = row.split(|&b| b == CSV_COLUMN_SEP).nth(col).unwrap();
                let actual = std::str::from_utf8(cell).unwrap().parse::<f64>().unwrap();
                assert_eq!(actual, f64::from(expected) + 0.5);
            }
        } else {
            assert_eq!(table, "timeseries_metrics");
            let mut tuples = raw.strip_prefix(&PG_BINARY_COPY_HEADER).unwrap();
            for expected in values {
                let count = u16::from_be_bytes(tuples[..2].try_into().unwrap()) as usize;
                assert_eq!(count, columns.split(',').count());
                tuples = &tuples[2..];
                for i in 0..count {
                    let len = i32::from_be_bytes(tuples[..4].try_into().unwrap());
                    tuples = &tuples[4..];
                    if i == col {
                        assert_eq!(len, 8);
                        assert_eq!(tuples[..8], (f64::from(expected) + 0.5).to_be_bytes());
                    }
                    tuples = &tuples[len.max(0) as usize..];
                }
            }
            assert_eq!(tuples, PG_BINARY_COPY_TRAILER);
        }
    }

    #[test]
    fn fails_on_truncated_headers_and_rejected_metrics() {
        let input = packet(0, b"");
        for n in 0..input.len() {
            assert!(encode(&input[..n]).is_err());
        }
        assert!(encode(&packet(0, b"\x0a\xff")).is_err());
    }
}

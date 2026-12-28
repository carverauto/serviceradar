use super::*;

#[test]
fn arena_formatters_and_ids_zero_alloc_1000_iters() {
    let mut arena = ScratchArena::with_defaults();
    let mut buf = BytesMut::with_capacity(4096);
    let mut csv_sink = TableRowSink::new(TableId::Logs, SinkFormat::StarRocksCsv, 64 * 1024, 128);
    let mut pg_sink = TableRowSink::new(TableId::Logs, SinkFormat::CnpgBinaryCopy, 64 * 1024, 128);
    let trap_raw = build_otlp_logs_payload(
        "snmptrapd.example.com",
        "linkDown interface eth0 on host01.example.com",
        "192.0.2.10",
    );
    let trap_zstd = zstd::encode_all(trap_raw.as_slice(), 3).expect("zstd compress fixture");
    // Warm-up pass initializes any lazy state and sizes scratch buffers.
    let decomp_len = arena.decompress_zstd(&trap_zstd).unwrap().len();
    assert!(decomp_len > 0);
    arena.reset_scratch();
    csv_sink.clear_reuse();
    pg_sink.clear_reuse();
    let mut uuid_out = [0u8; 36];
    let mut v4_out = [0u8; 36];
    let mut key_out = [0u8; 64];
    let mut attr_hash_out = [0u8; 32];
    let mut trace_hex = [0u8; 32];
    let mut span_hex = [0u8; 16];
    let mut digest_hex = [0u8; 64];
    let rows_written = sealed(|| {
        let mut total_rows = 0usize;
        for i in 0..HOTPATH_ITERATIONS {
            let decompressed = arena.decompress_zstd(&trap_zstd).unwrap();
            black_box(decompressed.len());
            buf.clear();
            write_datetime_micros(&mut buf, SYNTHETIC_TS_MICROS + i as i64);
            write_uuid_lower(&mut buf, &SYNTHETIC_UUID);
            write_i64(&mut buf, -42);
            write_u64(&mut buf, i as u64);
            write_f64(&mut buf, 1.25, CSV_NULL_LITERAL);
            write_bool(&mut buf, (i & 1) == 0);
            write_csv_field(&mut buf, Some("host01.example.com")).unwrap();
            write_json_escaped_str(&mut buf, "login failed password=example-not-a-secret");
            black_box(buf.len());
            let ts_ms = timestamp_ms_from_micros(SYNTHETIC_TS_MICROS + i as i64);
            deterministic_uuid_v7(
                ts_ms,
                b"log:msg:00000000-0000-4000-8000-000000000001:0",
                &mut uuid_out,
            );
            deterministic_uuid_v7(
                ts_ms,
                b"evt:00000000-0000-4000-8000-000000000001",
                &mut v4_out,
            );
            length_prefixed_key_id(
                &[
                    Some(b"GET /api/v1/health"),
                    Some(b"edge-api.example.com"),
                    None,
                ],
                &mut key_out,
            );
            otlp_attributes_hash_v2(
                b"{\"env\":\"lab\"}",
                "inst-01",
                "otlp-normalized-v1",
                &mut attr_hash_out,
            );
            let t_ok = otel_trace_id_hex(&SYNTHETIC_TRACE_ID, &mut trace_hex);
            let s_ok = otel_span_id_hex(&SYNTHETIC_SPAN_ID, &mut span_hex);
            black_box((t_ok, s_ok, &uuid_out, &v4_out, &key_out, &attr_hash_out));
            // StarRocks CSV row sink (all 24 Logs columns)
            csv_sink.clear_reuse();
            csv_sink.begin_row(i as u32);
            csv_sink.push_uuid(&SYNTHETIC_UUID);
            csv_sink.push_timestamp_micros(SYNTHETIC_TS_MICROS);
            csv_sink.push_str("host01.example.com");
            csv_sink.push_str("INFO");
            csv_sink.push_i32(9);
            csv_sink.push_str("login failed password=example-not-a-secret");
            for _ in 6..TableId::Logs.starrocks_columns().len() {
                csv_sink.push_null();
            }
            csv_sink.end_row().unwrap();
            csv_sink.digest_hex(&mut digest_hex);
            total_rows += csv_sink.row_count();
            // CNPG PGCOPY binary row sink (all 24 Logs columns)
            pg_sink.clear_reuse();
            pg_sink.begin_row(i as u32);
            pg_sink.push_uuid(&SYNTHETIC_UUID);
            pg_sink.push_timestamp_micros(SYNTHETIC_TS_MICROS);
            pg_sink.push_str("host01.example.com");
            pg_sink.push_str("INFO");
            pg_sink.push_i32(9);
            pg_sink.push_json_raw("{\"source_ip\":\"192.0.2.10\"}");
            for _ in 6..TableId::Logs.starrocks_columns().len() {
                pg_sink.push_null();
            }
            pg_sink.end_row().unwrap();
            total_rows += pg_sink.row_count();
            arena.reset_scratch();
        }
        total_rows
    });
    assert_eq!(rows_written, HOTPATH_ITERATIONS * 2);
}

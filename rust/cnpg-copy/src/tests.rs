use chrono::{TimeZone, Utc};
use serde_json::json;
use uuid::Uuid;

use crate::{
    ColumnSpec, ConflictClause, EncodeError, PG_BINARY_COPY_HEADER, PG_BINARY_COPY_TRAILER,
    PgBinaryCopyEncoder, PgColumnType, PgErrorClass, TableCopySpec, classify_sqlstate, quote_ident,
};

struct Cursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn take(&mut self, n: usize) -> &'a [u8] {
        let out = &self.bytes[self.pos..self.pos + n];
        self.pos += n;
        out
    }

    fn read_u8(&mut self) -> u8 {
        self.take(1)[0]
    }

    fn read_i16(&mut self) -> i16 {
        i16::from_be_bytes(self.take(2).try_into().unwrap())
    }

    fn read_i32(&mut self) -> i32 {
        i32::from_be_bytes(self.take(4).try_into().unwrap())
    }

    fn read_i64(&mut self) -> i64 {
        i64::from_be_bytes(self.take(8).try_into().unwrap())
    }

    fn read_f32(&mut self) -> f32 {
        f32::from_bits(u32::from_be_bytes(self.take(4).try_into().unwrap()))
    }

    fn read_f64(&mut self) -> f64 {
        f64::from_bits(u64::from_be_bytes(self.take(8).try_into().unwrap()))
    }

    fn remaining(&self) -> usize {
        self.bytes.len() - self.pos
    }
}

#[test]
fn binary_copy_encodes_every_column_type_and_trailer() {
    let mut enc = PgBinaryCopyEncoder::new(12, 256);
    assert!(enc.is_empty());

    let uuid = Uuid::from_bytes([
        0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xa0, 0xb0, 0xc0, 0xd0, 0xe0, 0xf0,
        0x01,
    ]);
    // Exactly PostgreSQL epoch: 2000-01-01T00:00:00Z -> 0 microseconds.
    let pg_epoch = Utc.with_ymd_and_hms(2000, 1, 1, 0, 0, 0).unwrap();
    let payload_json = json!({"k": "v", "n": 3});

    enc.begin_row().unwrap();
    enc.write_bool(true).unwrap();
    enc.write_i16(-123).unwrap();
    enc.write_i32(456_789).unwrap();
    enc.write_i64(-9_876_543_210).unwrap();
    enc.write_f32(1.5).unwrap();
    enc.write_f64(3.25).unwrap();
    enc.write_text("hello-utf8-λ").unwrap();
    enc.write_bytea(&[0xde, 0xad, 0xbe, 0xef]).unwrap();
    enc.write_jsonb(&payload_json).unwrap();
    enc.write_uuid(&uuid).unwrap();
    enc.write_timestamptz(&pg_epoch).unwrap();
    enc.write_null().unwrap();

    assert_eq!(enc.row_count(), 1);
    let out = enc.finish().unwrap();

    // Encoder must be cleanly reset for reuse.
    assert!(enc.is_empty());
    assert_eq!(enc.len(), PG_BINARY_COPY_HEADER.len());

    let mut cur = Cursor::new(&out);
    assert_eq!(cur.take(19), &PG_BINARY_COPY_HEADER);
    assert_eq!(cur.read_i16(), 12);

    assert_eq!(cur.read_i32(), 1);
    assert_eq!(cur.read_u8(), 1);

    assert_eq!(cur.read_i32(), 2);
    assert_eq!(cur.read_i16(), -123);

    assert_eq!(cur.read_i32(), 4);
    assert_eq!(cur.read_i32(), 456_789);

    assert_eq!(cur.read_i32(), 8);
    assert_eq!(cur.read_i64(), -9_876_543_210);

    assert_eq!(cur.read_i32(), 4);
    assert_eq!(cur.read_f32(), 1.5);

    assert_eq!(cur.read_i32(), 8);
    assert_eq!(cur.read_f64(), 3.25);

    let text_len = cur.read_i32() as usize;
    assert_eq!(
        std::str::from_utf8(cur.take(text_len)).unwrap(),
        "hello-utf8-λ"
    );

    let bytea_len = cur.read_i32() as usize;
    assert_eq!(cur.take(bytea_len), &[0xde, 0xad, 0xbe, 0xef]);

    let jsonb_len = cur.read_i32() as usize;
    assert_eq!(cur.read_u8(), 1, "jsonb binary version byte must be 1");
    let json_decoded: serde_json::Value = serde_json::from_slice(cur.take(jsonb_len - 1)).unwrap();
    assert_eq!(json_decoded, payload_json);

    assert_eq!(cur.read_i32(), 16);
    assert_eq!(cur.take(16), uuid.as_bytes());

    assert_eq!(cur.read_i32(), 8);
    assert_eq!(cur.read_i64(), 0);

    assert_eq!(cur.read_i32(), -1, "NULL must encode as -1i32");

    assert_eq!(cur.take(2), &PG_BINARY_COPY_TRAILER);
    assert_eq!(cur.remaining(), 0);
}

#[test]
fn binary_copy_text_array_and_field_count_validation() {
    let mut enc = PgBinaryCopyEncoder::new(1, 128);
    enc.begin_row().unwrap();
    enc.write_text_array(&[Some("a"), None, Some("bc")])
        .unwrap();
    let out = enc.finish().unwrap();

    let mut cur = Cursor::new(&out);
    assert_eq!(cur.take(19), &PG_BINARY_COPY_HEADER);
    assert_eq!(cur.read_i16(), 1);
    let field_len = cur.read_i32() as usize;
    assert_eq!(field_len, 20 + (4 + 1) + 4 + (4 + 2));
    assert_eq!(cur.read_i32(), 1); // ndim
    assert_eq!(cur.read_i32(), 1); // has_null
    assert_eq!(cur.read_i32(), 25); // TEXT OID
    assert_eq!(cur.read_i32(), 3); // len
    assert_eq!(cur.read_i32(), 1); // lower bound
    assert_eq!(cur.read_i32(), 1);
    assert_eq!(cur.take(1), b"a");
    assert_eq!(cur.read_i32(), -1);
    assert_eq!(cur.read_i32(), 2);
    assert_eq!(cur.take(2), b"bc");
    assert_eq!(cur.take(2), &PG_BINARY_COPY_TRAILER);

    // Mismatched column count must fail cleanly.
    let mut bad = PgBinaryCopyEncoder::new(2, 64);
    bad.begin_row().unwrap();
    bad.write_i32(7).unwrap();
    assert!(matches!(
        bad.finish(),
        Err(EncodeError::FieldCountMismatch {
            wrote: 1,
            expected: 2
        })
    ));
}

#[test]
fn sql_generation_and_identifier_quoting() {
    assert_eq!(quote_ident("simple"), "\"simple\"");
    assert_eq!(quote_ident("we\"ird"), "\"we\"\"ird\"");

    let spec = TableCopySpec::new(
        "platform",
        "otel_logs",
        vec![
            ColumnSpec::new("ts", PgColumnType::Timestamptz),
            ColumnSpec::new("id", PgColumnType::Uuid),
            ColumnSpec::new("body", PgColumnType::Text),
            ColumnSpec::new("attrs", PgColumnType::Jsonb),
        ],
        ConflictClause::ColumnsDoNothing(vec!["ts".to_owned(), "id".to_owned()]),
    );
    spec.validate().unwrap();
    assert_eq!(spec.staging_table_name(), "_sr_stage_otel_logs");
    assert_eq!(
        spec.create_staging_sql(),
        r#"CREATE TEMP TABLE "_sr_stage_otel_logs" (LIKE "platform"."otel_logs" INCLUDING DEFAULTS) ON COMMIT DROP"#
    );
    assert_eq!(
        spec.copy_staging_sql(),
        r#"COPY "_sr_stage_otel_logs" ("ts", "id", "body", "attrs") FROM STDIN WITH (FORMAT binary)"#
    );
    assert_eq!(
        spec.insert_from_staging_sql(),
        r#"INSERT INTO "platform"."otel_logs" ("ts", "id", "body", "attrs") SELECT "ts", "id", "body", "attrs" FROM "_sr_stage_otel_logs" ON CONFLICT ("ts", "id") DO NOTHING"#
    );

    let default_conflict = TableCopySpec::new(
        "platform",
        "very_long_telemetry_table_name_that_exceeds_postgresql_identifier_limit_by_far",
        vec![ColumnSpec::new("id", PgColumnType::Uuid)],
        ConflictClause::DoNothing,
    );
    default_conflict.validate().unwrap();
    assert!(default_conflict.staging_table_name().len() <= 63);
    assert!(
        default_conflict
            .insert_from_staging_sql()
            .ends_with("ON CONFLICT DO NOTHING")
    );
}

#[test]
fn sqlstate_classification_matches_transient_failure() {
    // Transient/operational classes: 08, 40, 42 (syntax/access/schema/DDL), 53, 57, 58
    for code in [
        "08006", "08003", "40001", "40P01", "42501", "42601", "42703", "42883", "42P01", "42P07",
        "53300", "57P01", "57014", "58000",
    ] {
        let class = classify_sqlstate(code);
        assert_eq!(
            class,
            PgErrorClass::Transient,
            "expected {code} to be Transient"
        );
        assert!(class.is_retryable(), "expected {code} to be retryable");
    }

    // Specific transient codes: lock_not_available & read_only_sql_transaction
    for code in ["55P03", "25006"] {
        let class = classify_sqlstate(code);
        assert_eq!(
            class,
            PgErrorClass::Transient,
            "expected {code} to be Transient"
        );
        assert!(class.is_retryable(), "expected {code} to be retryable");
    }

    // Row-level data and constraint errors stay DataError (non-retryable poison isolation)
    for code in ["22001", "22P02", "23502", "23503", "23505", "23514"] {
        let class = classify_sqlstate(code);
        assert_eq!(
            class,
            PgErrorClass::DataError,
            "expected {code} to be DataError"
        );
        assert!(!class.is_retryable(), "expected {code} not to be retryable");
    }
}

#[test]
fn binary_copy_rejects_negative_field_count_without_writing_a_trailer() {
    let mut enc = PgBinaryCopyEncoder::new(1, 64);
    assert!(matches!(
        enc.begin_row_with_cols(-1),
        Err(EncodeError::NegativeColumnCount(-1))
    ));
    assert_eq!(enc.len(), PG_BINARY_COPY_HEADER.len());
    assert_eq!(enc.row_count(), 0);

    let mut negative = PgBinaryCopyEncoder::new(-1, 64);
    assert!(matches!(
        negative.begin_row(),
        Err(EncodeError::NegativeColumnCount(-1))
    ));
}

#[test]
fn binary_copy_rejects_fields_outside_a_row_and_beyond_its_width() {
    let mut enc = PgBinaryCopyEncoder::new(1, 64);
    assert!(matches!(enc.write_i32(1), Err(EncodeError::NotInRow)));
    assert!(matches!(enc.write_text("x"), Err(EncodeError::NotInRow)));
    assert_eq!(enc.len(), PG_BINARY_COPY_HEADER.len());

    enc.begin_row().unwrap();
    enc.write_null().unwrap();
    let len_after_row = enc.len();
    assert!(matches!(
        enc.write_bool(true),
        Err(EncodeError::TooManyFields { expected: 1 })
    ));
    assert_eq!(enc.len(), len_after_row);

    let out = enc.finish().unwrap();
    assert_eq!(
        &out[..],
        [
            &PG_BINARY_COPY_HEADER[..],
            &1i16.to_be_bytes(),
            &(-1i32).to_be_bytes(),
            &PG_BINARY_COPY_TRAILER,
        ]
        .concat()
    );
    assert!(matches!(enc.write_null(), Err(EncodeError::NotInRow)));
}

#[test]
fn binary_copy_begin_row_reports_previous_row_incomplete() {
    let mut enc = PgBinaryCopyEncoder::new(2, 64);
    enc.begin_row().unwrap();
    enc.write_i64(5).unwrap();
    assert!(matches!(
        enc.begin_row(),
        Err(EncodeError::PreviousRowIncomplete {
            wrote: 1,
            expected: 2
        })
    ));
}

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

//! CNPG binary COPY sink tests, checked against the PostgreSQL binary COPY
//! tuple layout (`int16` field count, then `int32` length + bytes per field,
//! `-1` for NULL) and the `array_send` / `jsonb_send` wire formats.

use serviceradar_cnpg_copy::{PG_BINARY_COPY_HEADER, PG_EPOCH_UNIX_MICROS, PgColumnType};

use crate::arena::{FieldFault, RowError, SinkFormat, TableRowSink};
use crate::tables::TableId;

type Field = Option<Vec<u8>>;

fn parse_tuples(mut bytes: &[u8]) -> Vec<Vec<Field>> {
    let mut rows = Vec::new();
    while !bytes.is_empty() {
        let count = i16::from_be_bytes([bytes[0], bytes[1]]);
        assert!(count >= 0, "tuple field count must not be the trailer");
        bytes = &bytes[2..];
        let mut fields = Vec::new();
        for _ in 0..count {
            let len = i32::from_be_bytes(bytes[..4].try_into().unwrap());
            bytes = &bytes[4..];
            if len < 0 {
                fields.push(None);
            } else {
                fields.push(Some(bytes[..len as usize].to_vec()));
                bytes = &bytes[len as usize..];
            }
        }
        rows.push(fields);
    }
    rows
}

fn pg_type_of(table: TableId, column: &str) -> Option<PgColumnType> {
    let spec = table.cnpg_copy_spec()?;
    spec.columns
        .iter()
        .find(|c| c.name == column)
        .map(|c| c.pg_type)
}

fn push_row(
    sink: &mut TableRowSink,
    table: TableId,
    special: &dyn Fn(&str, &mut TableRowSink) -> bool,
) {
    for (i, name) in table.starrocks_columns().iter().enumerate() {
        if special(name, sink) {
            continue;
        }
        match pg_type_of(table, name) {
            Some(PgColumnType::Uuid) => sink.push_uuid(&[i as u8; 16]),
            Some(PgColumnType::Timestamptz) => {
                sink.push_timestamp_micros(PG_EPOCH_UNIX_MICROS + i as i64)
            }
            Some(PgColumnType::Integer) => sink.push_i32(i as i32),
            Some(PgColumnType::BigInt) => sink.push_i64(i as i64),
            Some(PgColumnType::DoublePrecision) => sink.push_f64(i as f64),
            Some(PgColumnType::Boolean) => sink.push_bool(true),
            Some(PgColumnType::Jsonb) => sink.push_json_raw("{}"),
            Some(PgColumnType::TextArray) => sink.push_json_raw("[]"),
            _ => sink.push_str(name),
        }
    }
}

fn no_special(_: &str, _: &mut TableRowSink) -> bool {
    false
}

fn one_row(table: TableId, special: &dyn Fn(&str, &mut TableRowSink) -> bool) -> Vec<Field> {
    let mut sink = TableRowSink::new(table, SinkFormat::CnpgBinaryCopy, 4096, 4);
    sink.begin_row(1);
    push_row(&mut sink, table, special);
    sink.end_row().unwrap();
    assert!(!sink.bytes().starts_with(&PG_BINARY_COPY_HEADER[..11]));
    let mut rows = parse_tuples(sink.bytes());
    assert_eq!(rows.len(), 1);
    rows.remove(0)
}

#[test]
fn cnpg_tuples_use_the_cnpg_column_count_and_skip_starrocks_only_columns() {
    let cases = [
        (TableId::OtelMetricPoints, 22, 21),
        (TableId::OtelMetrics, 24, 23),
        (TableId::Events, 34, 29),
        (TableId::Logs, 24, 24),
    ];
    for (table, starrocks_count, cnpg_count) in cases {
        assert_eq!(table.starrocks_columns().len(), starrocks_count);
        let fields = one_row(table, &no_special);
        assert_eq!(fields.len(), cnpg_count, "{table:?}");
    }

    let points = one_row(TableId::OtelMetricPoints, &|name, sink| {
        if name == "id" {
            sink.push_str("starrocks-only-id");
            return true;
        }
        false
    });
    assert_eq!(
        points[0].as_deref(),
        Some(&1i64.to_be_bytes()[..]),
        "first field is timestamp"
    );
    assert!(!points.iter().flatten().any(|f| f == b"starrocks-only-id"));
    assert_eq!(points[1].as_deref(), Some(&b"metric_name"[..]));

    let events = one_row(TableId::Events, &no_special);
    for dropped in [
        "source",
        "src_endpoint_ip",
        "firewall_rule_name",
        "source_type",
        "event_type",
    ] {
        assert!(
            !events.iter().flatten().any(|f| f == dropped.as_bytes()),
            "{dropped}"
        );
    }
    assert!(events.iter().flatten().any(|f| f == b"message"));
}

#[test]
fn json_is_prefixed_only_for_jsonb_columns() {
    let attrs = r#"{"k":"v"}"#;
    let logs = one_row(TableId::Logs, &|name, sink| {
        if matches!(
            name,
            "scope_attributes" | "attributes" | "resource_attributes"
        ) {
            sink.push_json_raw(attrs);
            return true;
        }
        false
    });
    for idx in [20, 21, 22] {
        assert_eq!(
            logs[idx].as_deref(),
            Some(attrs.as_bytes()),
            "logs TEXT column {idx}"
        );
    }

    let bmp = one_row(TableId::BmpRoutingEvents, &|name, sink| {
        if name == "metadata" {
            sink.push_json_raw(attrs);
            return true;
        }
        false
    });
    let mut jsonb = vec![1u8];
    jsonb.extend_from_slice(attrs.as_bytes());
    assert_eq!(bmp[11].as_deref(), Some(&jsonb[..]));
}

fn text_array_bytes(elements: &[Option<&str>]) -> Vec<u8> {
    let mut out = Vec::new();
    if elements.is_empty() {
        out.extend_from_slice(&0i32.to_be_bytes());
        out.extend_from_slice(&0i32.to_be_bytes());
        out.extend_from_slice(&25i32.to_be_bytes());
        return out;
    }
    out.extend_from_slice(&1i32.to_be_bytes());
    out.extend_from_slice(&i32::from(elements.iter().any(Option::is_none)).to_be_bytes());
    out.extend_from_slice(&25i32.to_be_bytes());
    out.extend_from_slice(&(elements.len() as i32).to_be_bytes());
    out.extend_from_slice(&1i32.to_be_bytes());
    for e in elements {
        match e {
            Some(s) => {
                out.extend_from_slice(&(s.len() as i32).to_be_bytes());
                out.extend_from_slice(s.as_bytes());
            }
            None => out.extend_from_slice(&(-1i32).to_be_bytes()),
        }
    }
    out
}

fn ecmp_field(raw: &'static str) -> Result<Field, RowError> {
    let mut sink = TableRowSink::new(TableId::MtrHops, SinkFormat::CnpgBinaryCopy, 1024, 2);
    sink.begin_row(1);
    push_row(&mut sink, TableId::MtrHops, &move |name, sink| {
        if name == "ecmp_addrs" {
            sink.push_json_raw(raw);
            return true;
        }
        false
    });
    sink.end_row()?;
    Ok(parse_tuples(sink.bytes()).remove(0).remove(8))
}

#[test]
fn text_array_column_is_encoded_as_a_binary_text_array() {
    let cases: [(&str, Vec<Option<&str>>); 4] = [
        (
            r#"["192.0.2.1","198.51.100.7"]"#,
            vec![Some("192.0.2.1"), Some("198.51.100.7")],
        ),
        (" [ ] ", vec![]),
        (
            r#"["a\"b\\c","\u00e9\ud83d\ude00",null]"#,
            vec![Some("a\"b\\c"), Some("é😀"), None],
        ),
        ("[\n \"x\"\n]", vec![Some("x")]),
    ];
    for (raw, expected) in cases {
        assert_eq!(
            ecmp_field(raw).unwrap(),
            Some(text_array_bytes(&expected)),
            "{raw}"
        );
    }
    assert_eq!(ecmp_field("null").unwrap(), None);

    let mismatch = RowError::Field {
        column: 8,
        fault: FieldFault::TypeMismatch,
    };
    assert_eq!(ecmp_field("[1,2]"), Err(mismatch));
    assert_eq!(ecmp_field(r#"{"a":"b"}"#), Err(mismatch));
    let invalid = RowError::Field {
        column: 8,
        fault: FieldFault::InvalidJson,
    };
    assert_eq!(ecmp_field(r#"["a""#), Err(invalid));
    assert_eq!(ecmp_field(r#"["a"] x"#), Err(invalid));
    let nul = RowError::Field {
        column: 8,
        fault: FieldFault::NulInText,
    };
    assert_eq!(ecmp_field(r#"["a\u0000b"]"#), Err(nul));
}

#[test]
fn nul_bytes_in_text_reject_the_row_in_cnpg_mode() {
    let mut sink = TableRowSink::new(TableId::Logs, SinkFormat::CnpgBinaryCopy, 4096, 4);
    sink.begin_row(5);
    push_row(&mut sink, TableId::Logs, &|name, sink| {
        if name == "body" {
            sink.push_str("before\0after");
            return true;
        }
        false
    });
    assert_eq!(
        sink.end_row(),
        Err(RowError::Field {
            column: 5,
            fault: FieldFault::NulInText
        })
    );
    assert!(sink.bytes().is_empty());
    assert_eq!(sink.rejected()[0].msg_idx, 5);
}

#[test]
fn integer_widths_follow_the_cnpg_column_type() {
    let row = one_row(TableId::Logs, &|name, sink| {
        if name == "severity_number" {
            sink.push_i64(17);
            return true;
        }
        false
    });
    assert_eq!(
        row[4].as_deref(),
        Some(&17i32.to_be_bytes()[..]),
        "integer column gets 4 bytes"
    );

    let mut sink = TableRowSink::new(TableId::Logs, SinkFormat::CnpgBinaryCopy, 4096, 4);
    sink.begin_row(1);
    push_row(&mut sink, TableId::Logs, &|name, sink| {
        if name == "severity_number" {
            sink.push_i64(i64::from(i32::MAX) + 1);
            return true;
        }
        false
    });
    assert_eq!(
        sink.end_row(),
        Err(RowError::Field {
            column: 4,
            fault: FieldFault::OutOfRange
        })
    );
}

#[test]
fn starrocks_only_tables_are_discarded_in_cnpg_mode() {
    let mut sink = TableRowSink::new(TableId::ExposureFacts, SinkFormat::CnpgBinaryCopy, 256, 2);
    assert!(sink.discards_rows());
    sink.begin_row(1);
    for _ in 0..sink.expected_columns() {
        sink.push_i64(1);
    }
    sink.end_row().unwrap();
    assert!(sink.bytes().is_empty());
    assert!(sink.is_empty());
}

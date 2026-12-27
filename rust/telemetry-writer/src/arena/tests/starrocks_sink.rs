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

//! StarRocks CSV / NDJSON sink regression tests.
//!
//! StarRocks stream load here sends unenclosed CSV with `\x1f` / `\x1e`
//! separators and no escape character, so StarRocks takes field bytes
//! literally. Consequences pinned below:
//! - backslashes are written verbatim (never doubled);
//! - a value containing a separator byte cannot be represented and rejects
//!   the row, which leaves the source message for the DLQ intact;
//! - SQL NULL is the bare field `\N`, so a string exactly equal to `\N` would
//!   silently load as NULL; that value also rejects the row, which is what
//!   keeps NULL and the literal string distinguishable.

use bytes::BytesMut;

use crate::arena::{
    FieldFault, RejectedRow, RowError, SinkFormat, TableRowSink, write_csv_field,
    write_json_raw_single_line,
};
use crate::tables::TableId;

fn dat_csv() -> TableRowSink {
    TableRowSink::new(
        TableId::DeviceAvailabilityTransitions,
        SinkFormat::StarRocksCsv,
        1024,
        8,
    )
}

fn push_dat_tail(sink: &mut TableRowSink) {
    for _ in 3..11 {
        sink.push_null();
    }
}

#[test]
fn csv_field_keeps_backslashes_literal_and_refuses_unrepresentable_values() {
    let mut buf = BytesMut::new();
    write_csv_field(&mut buf, Some(r"C:\dir\n \N x\\y")).unwrap();
    assert_eq!(&buf[..], br"C:\dir\n \N x\\y");

    buf.clear();
    write_csv_field(&mut buf, None).unwrap();
    assert_eq!(&buf[..], br"\N");

    for (value, fault) in [
        ("a\x1fb", FieldFault::CsvSeparator),
        ("a\x1eb", FieldFault::CsvSeparator),
        (r"\N", FieldFault::CsvNullMarker),
    ] {
        buf.clear();
        assert_eq!(write_csv_field(&mut buf, Some(value)), Err(fault));
        assert!(buf.is_empty(), "nothing may be written for {value:?}");
    }
}

#[test]
fn csv_raw_json_passes_backslash_escapes_through_unchanged() {
    let raw = r#"{"path":"C:\\dir","q":"say \"hi\"","u":"\u00e9"}"#;
    let mut sink = TableRowSink::new(TableId::BmpRoutingEvents, SinkFormat::StarRocksCsv, 1024, 4);
    sink.begin_row(1);
    for _ in 0..11 {
        sink.push_null();
    }
    sink.push_json_raw(raw);
    sink.push_null();
    sink.push_null();
    sink.end_row().unwrap();

    let fields: Vec<&[u8]> = sink.bytes()[..sink.bytes().len() - 1]
        .split(|b| *b == 0x1f)
        .collect();
    assert_eq!(fields.len(), 14);
    assert_eq!(fields[11], raw.as_bytes());
    let parsed: serde_json::Value = serde_json::from_slice(fields[11]).unwrap();
    assert_eq!(parsed["path"], r"C:\dir");
}

#[test]
fn csv_row_with_separator_or_null_marker_is_rolled_back() {
    let mut sink = dat_csv();
    sink.begin_row(1);
    sink.push_str("dev-01");
    sink.push_timestamp_micros(0);
    sink.push_str("up");
    push_dat_tail(&mut sink);
    sink.end_row().unwrap();
    let good = sink.bytes().to_vec();

    sink.begin_row(2);
    sink.push_str("dev\x1e02");
    sink.push_timestamp_micros(0);
    sink.push_str("up");
    push_dat_tail(&mut sink);
    let err = sink.end_row().unwrap_err();
    assert_eq!(
        err,
        RowError::Field {
            column: 0,
            fault: FieldFault::CsvSeparator
        }
    );

    sink.begin_row(3);
    sink.push_str("dev-03");
    sink.push_timestamp_micros(0);
    sink.push_str(r"\N");
    push_dat_tail(&mut sink);
    assert!(sink.end_row().is_err());

    assert_eq!(sink.bytes(), &good[..], "rejected rows leave no bytes");
    assert_eq!(sink.row_count(), 1);
    assert_eq!(sink.slices().len(), 1);
    assert_eq!(
        sink.rejected(),
        &[
            RejectedRow {
                msg_idx: 2,
                error: err
            },
            RejectedRow {
                msg_idx: 3,
                error: RowError::Field {
                    column: 2,
                    fault: FieldFault::CsvNullMarker
                }
            },
        ]
    );
}

#[test]
fn end_row_rejects_wrong_column_counts() {
    let mut sink = dat_csv();
    sink.begin_row(1);
    sink.push_str("dev-01");
    assert_eq!(
        sink.end_row(),
        Err(RowError::ColumnCount {
            pushed: 1,
            expected: 11
        })
    );

    sink.begin_row(2);
    for _ in 0..12 {
        sink.push_null();
    }
    assert_eq!(
        sink.end_row(),
        Err(RowError::ColumnCount {
            pushed: 12,
            expected: 11
        })
    );
    assert!(sink.bytes().is_empty());
    assert_eq!(sink.end_row(), Err(RowError::NotInRow));

    sink.begin_row(3);
    sink.push_null();
    sink.begin_row(4);
    assert_eq!(sink.rejected()[2].error, RowError::Unterminated);
    assert_eq!(sink.rejected()[2].msg_idx, 3);
}

#[test]
fn ndjson_raw_json_keeps_one_line_per_row() {
    let pretty = "{\r\n  \"a\": [1,\n 2],\n  \"s\": \"x\\ny\"\n}\n";
    let mut buf = BytesMut::new();
    write_json_raw_single_line(&mut buf, pretty).unwrap();
    assert!(!buf.contains(&b'\n') && !buf.contains(&b'\r'));
    let reparsed: serde_json::Value = serde_json::from_slice(&buf).unwrap();
    let original: serde_json::Value = serde_json::from_str(pretty).unwrap();
    assert_eq!(reparsed, original);

    buf.clear();
    assert_eq!(
        write_json_raw_single_line(&mut buf, "{\"s\":\"raw\nbreak\"}"),
        Err(FieldFault::InvalidJson)
    );

    let mut sink = TableRowSink::new(
        TableId::BmpRoutingEvents,
        SinkFormat::StarRocksNdJson,
        1024,
        4,
    );
    for msg in 1..=2 {
        sink.begin_row(msg);
        for _ in 0..11 {
            sink.push_null();
        }
        sink.push_json_raw(pretty);
        sink.push_str("line1\nline2");
        sink.push_null();
        sink.end_row().unwrap();
    }
    let text = std::str::from_utf8(sink.bytes()).unwrap();
    let lines: Vec<&str> = text.split_terminator('\n').collect();
    assert_eq!(lines.len(), 2);
    for line in lines {
        let row: serde_json::Value = serde_json::from_str(line).unwrap();
        assert_eq!(row["metadata"], original);
        assert_eq!(row["raw_data"], "line1\nline2");
    }
}

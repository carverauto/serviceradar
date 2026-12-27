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

//! Unified per-table row sink supporting StarRocks delimited CSV, NDJSON, and
//! PostgreSQL binary `COPY` tuples.
//!
//! Transforms push values in StarRocks column order. In CNPG mode each column
//! maps onto the table's CNPG `COPY` spec: columns CNPG lacks are skipped,
//! values are encoded for the declared CNPG type, and tuples carry the CNPG
//! column count. The sink emits tuples only; the `PGCOPY` header and trailer
//! are added once per load by [`crate::coalescer::TableBuffer::materialize`].

use bytes::{BufMut, BytesMut};
use sha2::{Digest, Sha256};

use super::cnpg_field as pg;
use super::cnpg_plan::{CnpgPlan, Slot};
use super::formatters::{
    write_bool, write_csv_field, write_datetime_micros, write_f64, write_i64,
    write_json_escaped_str, write_json_raw_single_line, write_u64, write_uuid_lower,
};
use super::row_error::{FieldFault, RejectedRow, RowError};
use super::{CSV_COLUMN_SEP, CSV_NULL_LITERAL, CSV_ROW_DELIM};
use crate::tables::TableId;
use crate::transforms::ids::encode_hex_lower;

/// Wire format targeted by a [`TableRowSink`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SinkFormat {
    /// StarRocks delimited CSV (`\x1f` column sep, `\x1e` row delim) — default hot path.
    StarRocksCsv,
    /// StarRocks newline-delimited JSON — parity oracle & debugging format.
    StarRocksNdJson,
    /// PostgreSQL binary `COPY` tuples for CNPG mode.
    CnpgBinaryCopy,
}

/// Recorded byte range inside [`TableRowSink::bytes`] for a single source message's row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RowSlice {
    pub msg_idx: u32,
    pub start: usize,
    pub end: usize,
}

/// Push methods never fail individually; the first unrepresentable value (or a
/// wrong column count) makes [`end_row`](Self::end_row) roll the row back,
/// return the [`RowError`], and record it in [`rejected`](Self::rejected).
pub struct TableRowSink {
    table: TableId,
    pub(super) format: SinkFormat,
    pub(super) columns: &'static [&'static str],
    cnpg: Option<CnpgPlan>,
    pub(super) buf: BytesMut,
    pub(super) slices: Vec<RowSlice>,
    rejected: Vec<RejectedRow>,
    pub(super) row_count: usize,
    pub(super) active_msg_idx: u32,
    pub(super) active_row_start: usize,
    pub(super) active_field_idx: usize,
    pub(super) in_row: bool,
    pub(super) row_error: Option<RowError>,
}

impl TableRowSink {
    /// Creates a pre-allocated sink for `table` in `format`.
    pub fn new(table: TableId, format: SinkFormat, capacity: usize, row_capacity: usize) -> Self {
        let columns = table.starrocks_columns();
        let cnpg =
            (format == SinkFormat::CnpgBinaryCopy).then(|| CnpgPlan::for_table(table, columns));
        Self {
            table,
            format,
            columns,
            cnpg,
            buf: BytesMut::with_capacity(capacity),
            slices: Vec::with_capacity(row_capacity),
            rejected: Vec::with_capacity(16),
            row_count: 0,
            active_msg_idx: 0,
            active_row_start: 0,
            active_field_idx: 0,
            in_row: false,
            row_error: None,
        }
    }

    #[inline]
    pub fn table(&self) -> TableId {
        self.table
    }

    #[inline]
    pub fn format(&self) -> SinkFormat {
        self.format
    }

    /// Number of values each row must push (the StarRocks column count).
    #[inline]
    pub fn expected_columns(&self) -> usize {
        self.columns.len()
    }

    /// `true` in CNPG mode for a StarRocks-only table: rows are accepted and
    /// dropped, because such tables have no CNPG store.
    #[inline]
    pub fn discards_rows(&self) -> bool {
        self.cnpg.as_ref().is_some_and(|p| p.discard)
    }

    #[inline]
    pub fn row_count(&self) -> usize {
        self.row_count
    }

    #[inline]
    pub fn byte_len(&self) -> usize {
        self.buf.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.row_count == 0
    }

    #[inline]
    pub fn bytes(&self) -> &[u8] {
        &self.buf
    }

    #[inline]
    pub fn slices(&self) -> &[RowSlice] {
        &self.slices
    }

    /// Rows rolled back since the last [`clear_reuse`](Self::clear_reuse).
    #[inline]
    pub fn rejected(&self) -> &[RejectedRow] {
        &self.rejected
    }

    /// Starts a new row attributed to source message `msg_idx`. An unfinished
    /// previous row is rolled back and recorded as [`RowError::Unterminated`].
    #[inline]
    pub fn begin_row(&mut self, msg_idx: u32) {
        if self.in_row {
            self.reject_active(RowError::Unterminated);
        }
        self.active_msg_idx = msg_idx;
        self.active_row_start = self.buf.len();
        self.active_field_idx = 0;
        self.row_error = None;
        self.in_row = true;
        match (&self.cnpg, self.format) {
            (Some(plan), _) if !plan.discard => {
                self.buf.extend_from_slice(&plan.field_count.to_be_bytes());
            }
            (_, SinkFormat::StarRocksNdJson) => self.buf.extend_from_slice(b"{"),
            _ => {}
        }
    }

    #[inline(always)]
    fn begin_field(&mut self) -> Slot {
        if !self.in_row {
            debug_assert!(false, "field pushed outside begin_row/end_row");
            return Slot::Skip;
        }
        let idx = self.active_field_idx;
        self.active_field_idx += 1;
        if idx >= self.columns.len() || self.row_error.is_some() {
            return Slot::Skip;
        }
        match self.format {
            SinkFormat::StarRocksCsv => {
                if idx > 0 {
                    self.buf.put_u8(CSV_COLUMN_SEP);
                }
                Slot::Csv(idx)
            }
            SinkFormat::StarRocksNdJson => {
                if idx > 0 {
                    self.buf.extend_from_slice(b",");
                }
                write_json_escaped_str(&mut self.buf, self.columns[idx]);
                self.buf.extend_from_slice(b":");
                Slot::NdJson(idx)
            }
            SinkFormat::CnpgBinaryCopy => match self.cnpg.as_ref().and_then(|p| p.targets[idx]) {
                Some(ty) => Slot::Cnpg(idx, ty),
                None => Slot::Skip,
            },
        }
    }

    #[inline]
    fn check(&mut self, column: usize, result: Result<(), FieldFault>) {
        if let Err(fault) = result {
            self.row_error
                .get_or_insert(RowError::Field { column, fault });
        }
    }

    #[inline]
    pub fn push_str(&mut self, value: &str) {
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(c) => {
                let r = write_csv_field(&mut self.buf, Some(value));
                self.check(c, r);
            }
            Slot::NdJson(_) => write_json_escaped_str(&mut self.buf, value),
            Slot::Cnpg(c, ty) => {
                let r = pg::put_str(&mut self.buf, ty, value);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_opt_str(&mut self, value: Option<&str>) {
        match value {
            Some(v) => self.push_str(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_i32(&mut self, value: i32) {
        self.push_i64(i64::from(value));
    }

    #[inline]
    pub fn push_opt_i32(&mut self, value: Option<i32>) {
        match value {
            Some(v) => self.push_i32(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_i64(&mut self, value: i64) {
        if self.csv_fast_slot() {
            write_i64(&mut self.buf, value);
            return;
        }
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) | Slot::NdJson(_) => write_i64(&mut self.buf, value),
            Slot::Cnpg(c, ty) => {
                let r = pg::put_int(&mut self.buf, ty, value);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_opt_i64(&mut self, value: Option<i64>) {
        match value {
            Some(v) => self.push_i64(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_u64(&mut self, value: u64) {
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) | Slot::NdJson(_) => write_u64(&mut self.buf, value),
            Slot::Cnpg(c, ty) => {
                let r = pg::put_uint(&mut self.buf, ty, value);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_f64(&mut self, value: f64) {
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) => write_f64(&mut self.buf, value, CSV_NULL_LITERAL),
            Slot::NdJson(_) => write_f64(&mut self.buf, value, b"null"),
            Slot::Cnpg(c, ty) => {
                let r = pg::put_float(&mut self.buf, ty, value);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_opt_f64(&mut self, value: Option<f64>) {
        match value {
            Some(v) => self.push_f64(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_bool(&mut self, value: bool) {
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) | Slot::NdJson(_) => write_bool(&mut self.buf, value),
            Slot::Cnpg(c, ty) => {
                let r = pg::put_bool(&mut self.buf, ty, value);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_opt_bool(&mut self, value: Option<bool>) {
        match value {
            Some(v) => self.push_bool(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_timestamp_micros(&mut self, unix_micros: i64) {
        if self.csv_fast_slot() {
            write_datetime_micros(&mut self.buf, unix_micros);
            return;
        }
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) => write_datetime_micros(&mut self.buf, unix_micros),
            Slot::NdJson(_) => {
                self.buf.extend_from_slice(b"\"");
                write_datetime_micros(&mut self.buf, unix_micros);
                self.buf.extend_from_slice(b"\"");
            }
            Slot::Cnpg(c, ty) => {
                let r = pg::put_timestamp(&mut self.buf, ty, unix_micros);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_opt_timestamp_micros(&mut self, unix_micros: Option<i64>) {
        match unix_micros {
            Some(v) => self.push_timestamp_micros(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_uuid(&mut self, bytes: &[u8; 16]) {
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) => write_uuid_lower(&mut self.buf, bytes),
            Slot::NdJson(_) => {
                self.buf.extend_from_slice(b"\"");
                write_uuid_lower(&mut self.buf, bytes);
                self.buf.extend_from_slice(b"\"");
            }
            Slot::Cnpg(c, ty) => {
                let r = pg::put_uuid(&mut self.buf, ty, bytes);
                self.check(c, r);
            }
        }
    }

    /// Writes pre-serialized raw JSON (e.g. an attributes or metadata document).
    ///
    /// CSV passes it through unescaped (separator bytes reject the row), NDJSON
    /// drops insignificant CR/LF so line framing holds, and CNPG encodes it for
    /// the declared column type (`jsonb`, `text`, or `text[]`).
    #[inline]
    pub fn push_json_raw(&mut self, raw_json: &str) {
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(c) => {
                let r = write_csv_field(&mut self.buf, Some(raw_json));
                self.check(c, r);
            }
            Slot::NdJson(c) => {
                let r = write_json_raw_single_line(&mut self.buf, raw_json);
                self.check(c, r);
            }
            Slot::Cnpg(c, ty) => {
                let r = pg::put_json(&mut self.buf, ty, raw_json);
                self.check(c, r);
            }
        }
    }

    #[inline]
    pub fn push_opt_json_raw(&mut self, raw_json: Option<&str>) {
        match raw_json {
            Some(v) => self.push_json_raw(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_null(&mut self) {
        if self.format == SinkFormat::StarRocksCsv
            && self.in_row
            && self.row_error.is_none()
            && (1..self.columns.len()).contains(&self.active_field_idx)
        {
            self.active_field_idx += 1;
            self.buf
                .extend_from_slice(&[CSV_COLUMN_SEP, CSV_NULL_LITERAL[0], CSV_NULL_LITERAL[1]]);
            return;
        }
        match self.begin_field() {
            Slot::Skip => {}
            Slot::Csv(_) => self.buf.extend_from_slice(CSV_NULL_LITERAL),
            Slot::NdJson(_) => self.buf.extend_from_slice(b"null"),
            Slot::Cnpg(..) => pg::put_null(&mut self.buf),
        }
    }

    pub(crate) fn repeat_fields(
        &mut self,
        span: &mut Option<(usize, usize, usize)>,
        reusable: bool,
        write: impl FnOnce(&mut Self),
    ) {
        let start = self.buf.len();
        if reusable && let Some((offset, len, count)) = *span {
            self.buf.resize(start + len, 0);
            self.buf.copy_within(offset..offset + len, start);
            self.active_field_idx += count;
            return;
        }
        let column = self.active_field_idx;
        write(self);
        if reusable && self.row_error.is_none() {
            *span = Some((
                start,
                self.buf.len() - start,
                self.active_field_idx - column,
            ));
        }
    }

    pub(super) fn reject_active(&mut self, error: RowError) {
        self.buf.truncate(self.active_row_start);
        self.in_row = false;
        self.row_error = None;
        self.rejected.push(RejectedRow {
            msg_idx: self.active_msg_idx,
            error,
        });
    }

    ///
    /// On a field fault or a column count other than
    /// [`expected_columns`](Self::expected_columns), the row's bytes are
    /// removed, the rejection is recorded, and the error is returned.
    pub fn end_row(&mut self) -> Result<(), RowError> {
        if !self.in_row {
            return Err(RowError::NotInRow);
        }
        let expected = self.columns.len();
        let error = self.row_error.or_else(|| {
            (self.active_field_idx != expected).then_some(RowError::ColumnCount {
                pushed: self.active_field_idx,
                expected,
            })
        });
        if let Some(error) = error {
            self.reject_active(error);
            return Err(error);
        }
        self.in_row = false;
        if self.discards_rows() {
            return Ok(());
        }
        match self.format {
            SinkFormat::StarRocksCsv => self.buf.put_u8(CSV_ROW_DELIM),
            SinkFormat::StarRocksNdJson => self.buf.extend_from_slice(b"}\n"),
            SinkFormat::CnpgBinaryCopy => {}
        }
        let end = self.buf.len();
        self.slices.push(RowSlice {
            msg_idx: self.active_msg_idx,
            start: self.active_row_start,
            end,
        });
        self.row_count += 1;
        Ok(())
    }

    /// Writes the current lowercase SHA-256 content digest into `out`.
    pub fn digest_hex(&self, out: &mut [u8; 64]) {
        let end = if self.in_row {
            self.active_row_start
        } else {
            self.buf.len()
        };
        let digest = Sha256::digest(&self.buf[..end]);
        encode_hex_lower(&digest, out);
    }

    /// Clears rows, byte buffer, slices and rejections while retaining capacity.
    pub fn clear_reuse(&mut self) {
        self.buf.clear();
        self.slices.clear();
        self.rejected.clear();
        self.row_count = 0;
        self.active_msg_idx = 0;
        self.active_row_start = 0;
        self.active_field_idx = 0;
        self.in_row = false;
        self.row_error = None;
    }
}

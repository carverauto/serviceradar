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

//! StarRocks CSV fast-path helpers for [`TableRowSink`].

use bytes::{BufMut, BytesMut};

use super::row_error::{FieldFault, RowError};
use super::sink::{RowSlice, SinkFormat, TableRowSink};
use super::{CSV_COLUMN_SEP, CSV_NULL_LITERAL, CSV_ROW_DELIM};

#[derive(Clone, Copy)]
pub(crate) struct SinkCheckpoint {
    buf_len: usize,
    slices_len: usize,
    row_count: usize,
}

impl TableRowSink {
    #[inline]
    pub(crate) fn checkpoint(&self) -> SinkCheckpoint {
        SinkCheckpoint {
            buf_len: self.buf.len(),
            slices_len: self.slices.len(),
            row_count: self.row_count,
        }
    }

    #[inline]
    pub(crate) fn restore(&mut self, cp: SinkCheckpoint) {
        self.buf.truncate(cp.buf_len);
        self.slices.truncate(cp.slices_len);
        self.row_count = cp.row_count;
        self.in_row = false;
        self.row_error = None;
    }

    #[inline(always)]
    pub(super) fn csv_fast_slot(&mut self) -> bool {
        if self.format == SinkFormat::StarRocksCsv
            && self.in_row
            && self.row_error.is_none()
            && self.active_field_idx < self.columns.len()
        {
            if self.active_field_idx > 0 {
                self.buf.put_u8(CSV_COLUMN_SEP);
            }
            self.active_field_idx += 1;
            true
        } else {
            false
        }
    }

    /// Direct StarRocks CSV row writer: reserves once, invokes `write(buf)`
    /// to emit the exact column sequence, validates rollback on error, and
    /// appends `CSV_ROW_DELIM` + `RowSlice`. Returns `None` for non-CSV formats.
    #[inline]
    pub fn try_write_csv_row(
        &mut self,
        msg_idx: u32,
        reserve: usize,
        write: impl FnOnce(&mut BytesMut) -> Result<(), (usize, FieldFault)>,
    ) -> Option<Result<(), RowError>> {
        if self.format != SinkFormat::StarRocksCsv {
            return None;
        }
        if self.in_row {
            self.reject_active(RowError::Unterminated);
        }
        let start = self.buf.len();
        self.active_msg_idx = msg_idx;
        self.active_row_start = start;
        self.buf.reserve(reserve);
        match write(&mut self.buf) {
            Ok(()) => {
                self.buf.put_u8(CSV_ROW_DELIM);
                let end = self.buf.len();
                self.slices.push(RowSlice {
                    msg_idx,
                    start,
                    end,
                });
                self.row_count += 1;
                Some(Ok(()))
            }
            Err((column, fault)) => {
                let err = RowError::Field { column, fault };
                self.reject_active(err);
                Some(Err(err))
            }
        }
    }

    /// Writes a known-safe ASCII field (no `\x1f`/`\x1e` separators, not `\N`)
    /// directly in CSV mode, falling back to [`Self::push_str`] for other formats.
    #[inline]
    pub fn push_safe_ascii(&mut self, value: &str) {
        debug_assert!(value.as_bytes() != CSV_NULL_LITERAL);
        debug_assert!(super::simd_scan::first_match_csv(value.as_bytes(), 0).is_none());
        if self.csv_fast_slot() {
            self.buf.extend_from_slice(value.as_bytes());
        } else {
            self.push_str(value);
        }
    }

    #[inline]
    pub fn push_opt_safe_ascii(&mut self, value: Option<&str>) {
        match value {
            Some(v) => self.push_safe_ascii(v),
            None => self.push_null(),
        }
    }

    #[inline]
    pub fn push_timestamp_micros_bytes(&mut self, unix_micros: i64, formatted: &[u8; 26]) {
        if self.csv_fast_slot() {
            self.buf.extend_from_slice(formatted);
            return;
        }
        self.push_timestamp_micros(unix_micros);
    }

    #[inline]
    pub fn push_nulls(&mut self, count: usize) {
        const CSV_NULLS_8: [u8; 24] = [
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
            CSV_COLUMN_SEP,
            b'\\',
            b'N',
        ];
        if count <= 8
            && self.format == SinkFormat::StarRocksCsv
            && self.in_row
            && self.row_error.is_none()
            && self.active_field_idx > 0
            && self.active_field_idx + count <= self.columns.len()
        {
            self.active_field_idx += count;
            self.buf.extend_from_slice(&CSV_NULLS_8[..count * 3]);
            return;
        }
        for _ in 0..count {
            self.push_null();
        }
    }
}

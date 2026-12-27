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

//! Row-level rejection reasons reported by [`super::TableRowSink::end_row`].

use thiserror::Error;

/// Why a single field value cannot be represented in the sink's wire format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum FieldFault {
    /// Unenclosed StarRocks CSV has no escape for the `0x1f` / `0x1e` separators.
    #[error("value contains a StarRocks CSV separator byte (0x1f or 0x1e)")]
    CsvSeparator,
    /// A string exactly equal to `\N` would load as SQL NULL in StarRocks CSV.
    #[error("value equals the StarRocks CSV NULL marker \\N")]
    CsvNullMarker,
    /// PostgreSQL `text` / `jsonb` values cannot contain `0x00`.
    #[error("value contains a NUL byte, which PostgreSQL text rejects")]
    NulInText,
    /// Raw JSON is malformed in a way the sink must not pass through.
    #[error("raw JSON value is malformed")]
    InvalidJson,
    /// The pushed value kind has no encoding for the CNPG column type.
    #[error("value kind cannot be encoded for the CNPG column type")]
    TypeMismatch,
    /// The pushed number does not fit the CNPG column type.
    #[error("value is out of range for the CNPG column type")]
    OutOfRange,
}

/// Why [`super::TableRowSink::end_row`] rejected (and rolled back) a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum RowError {
    #[error("column {column}: {fault}")]
    Field { column: usize, fault: FieldFault },
    #[error("row pushed {pushed} columns, table expects {expected}")]
    ColumnCount { pushed: usize, expected: usize },
    #[error("begin_row called before the previous row was ended")]
    Unterminated,
    #[error("end_row called without begin_row")]
    NotInRow,
}

/// A rejected row and the source message it came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RejectedRow {
    pub msg_idx: u32,
    pub error: RowError,
}

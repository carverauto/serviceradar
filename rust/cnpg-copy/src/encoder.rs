//! Zero-copy reusable PostgreSQL binary COPY wire format encoder.
//!
//! Wire format reference:
//! <https://www.postgresql.org/docs/current/sql-copy.html#id-1.9.3.55.9.4>

use bytes::{BufMut, Bytes, BytesMut};
use chrono::{DateTime, Utc};
use serde::Serialize;
use thiserror::Error;
use uuid::Uuid;

/// 11-byte PostgreSQL binary COPY signature followed by flags (0) and extension length (0).
pub const PG_BINARY_COPY_HEADER: [u8; 19] = [
    b'P', b'G', b'C', b'O', b'P', b'Y', b'\n', 0xff, b'\r', b'\n', b'\0', // signature
    0, 0, 0, 0, // flags field (0 = no OIDs)
    0, 0, 0, 0, // header extension area length (0)
];

/// 2-byte PostgreSQL binary COPY end-of-data trailer (`-1i16` big-endian).
pub const PG_BINARY_COPY_TRAILER: [u8; 2] = 0xffffu16.to_be_bytes();

/// Offset between the Unix epoch (1970-01-01) and PostgreSQL epoch (2000-01-01) in microseconds.
pub const PG_EPOCH_UNIX_MICROS: i64 = 946_684_800_000_000;

/// PostgreSQL `TEXT` OID used in binary `text[]` array headers.
const PG_TEXT_OID: i32 = 25;

/// Version byte prefixed to every PostgreSQL binary `jsonb` value.
const PG_JSONB_BINARY_VERSION: u8 = 1;

/// UTF-8 encoding of U+FFFD (REPLACEMENT CHARACTER) substituted for NUL.
const UTF8_REPLACEMENT: &[u8] = b"\xef\xbf\xbd";

#[inline]
fn sanitized_text_len(bytes: &[u8]) -> Result<usize, EncodeError> {
    if !bytes.contains(&0) {
        return Ok(bytes.len());
    }
    let nul_count = bytes.iter().filter(|&&b| b == 0).count();
    nul_count
        .checked_mul(UTF8_REPLACEMENT.len() - 1)
        .and_then(|extra| bytes.len().checked_add(extra))
        .ok_or(EncodeError::ValueTooLarge { len: usize::MAX })
}

#[inline]
fn write_sanitized_text(buf: &mut BytesMut, bytes: &[u8]) {
    if !bytes.contains(&0) {
        buf.extend_from_slice(bytes);
        return;
    }
    for (idx, chunk) in bytes.split(|&b| b == 0).enumerate() {
        if idx > 0 {
            buf.extend_from_slice(UTF8_REPLACEMENT);
        }
        buf.extend_from_slice(chunk);
    }
}

#[inline]
fn json_may_contain_nul(bytes: &[u8]) -> bool {
    bytes.contains(&0) || bytes.windows(6).any(|w| w == b"\\u0000")
}

/// Visits sanitized JSON slices, replacing raw `0x00` and unescaped `\u0000`
/// escapes with UTF-8 U+FFFD while leaving literal `\\u0000` intact.
fn for_each_json_sanitized_chunk(bytes: &[u8], mut emit: impl FnMut(&[u8])) {
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            0 => {
                if i > start {
                    emit(&bytes[start..i]);
                }
                emit(UTF8_REPLACEMENT);
                i += 1;
                start = i;
            }
            b'\\' => {
                if bytes[i..].starts_with(b"\\u0000") {
                    if i > start {
                        emit(&bytes[start..i]);
                    }
                    emit(UTF8_REPLACEMENT);
                    i += 6;
                    start = i;
                } else if i + 1 < bytes.len() {
                    i += 2;
                } else {
                    i += 1;
                }
            }
            _ => i += 1,
        }
    }
    if start < bytes.len() {
        emit(&bytes[start..]);
    }
}

/// Errors emitted while encoding binary COPY payloads.
#[derive(Debug, Error)]
pub enum EncodeError {
    #[error("field value length {len} exceeds PostgreSQL i32 limit")]
    ValueTooLarge { len: usize },
    #[error("row field count mismatch: wrote {wrote}, expected {expected}")]
    FieldCountMismatch { wrote: i16, expected: i16 },
    #[error("begin_row called before finishing previous row ({wrote}/{expected} fields)")]
    PreviousRowIncomplete { wrote: i16, expected: i16 },
    #[error("row field count {0} is negative (only the COPY trailer may use -1)")]
    NegativeColumnCount(i16),
    #[error("field written outside begin_row/finish_row")]
    NotInRow,
    #[error("row already has all {expected} fields")]
    TooManyFields { expected: i16 },
    #[error("timestamp is out of range for PostgreSQL int64 microseconds")]
    TimestampOutOfRange,
    #[error("JSON serialization failed: {0}")]
    Json(#[from] serde_json::Error),
}

/// Reusable worker-local encoder for PostgreSQL binary `COPY ... FROM STDIN WITH (FORMAT binary)`.
pub struct PgBinaryCopyEncoder {
    buf: BytesMut,
    num_columns: i16,
    initial_capacity: usize,
    row_count: usize,
    in_row: bool,
    current_row_expected: i16,
    current_row_written: i16,
}

impl PgBinaryCopyEncoder {
    /// Creates a new encoder expecting `num_columns` fields per row and writes the COPY header.
    #[must_use]
    pub fn new(num_columns: i16, capacity: usize) -> Self {
        let cap = capacity.max(PG_BINARY_COPY_HEADER.len() + PG_BINARY_COPY_TRAILER.len());
        let mut buf = BytesMut::with_capacity(cap);
        buf.extend_from_slice(&PG_BINARY_COPY_HEADER);
        Self {
            buf,
            num_columns,
            initial_capacity: cap,
            row_count: 0,
            in_row: false,
            current_row_expected: num_columns,
            current_row_written: 0,
        }
    }

    /// Returns the number of complete rows started since creation or the last `finish`/`reset`.
    #[must_use]
    pub fn row_count(&self) -> usize {
        self.row_count
    }

    /// Returns the current encoded byte length (including the 19-byte header).
    #[must_use]
    pub fn len(&self) -> usize {
        self.buf.len()
    }

    /// Returns `true` when no rows have been encoded yet.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.row_count == 0
    }

    /// Starts a new row with the encoder's configured column count.
    pub fn begin_row(&mut self) -> Result<(), EncodeError> {
        self.begin_row_with_cols(self.num_columns)
    }

    /// Starts a new row with an explicit, non-negative field count.
    ///
    /// The previous row must be complete; a partial one is reported as
    /// [`EncodeError::PreviousRowIncomplete`].
    pub fn begin_row_with_cols(&mut self, cols: i16) -> Result<(), EncodeError> {
        if cols < 0 {
            return Err(EncodeError::NegativeColumnCount(cols));
        }
        if self.in_row {
            if self.current_row_written != self.current_row_expected {
                return Err(EncodeError::PreviousRowIncomplete {
                    wrote: self.current_row_written,
                    expected: self.current_row_expected,
                });
            }
            self.in_row = false;
        }
        self.buf.put_i16(cols);
        self.in_row = true;
        self.current_row_expected = cols;
        self.current_row_written = 0;
        self.row_count += 1;
        Ok(())
    }

    /// Validates that the current row wrote exactly the expected number of fields.
    pub fn finish_row(&mut self) -> Result<(), EncodeError> {
        if self.in_row {
            if self.current_row_written != self.current_row_expected {
                return Err(EncodeError::FieldCountMismatch {
                    wrote: self.current_row_written,
                    expected: self.current_row_expected,
                });
            }
            self.in_row = false;
        }
        Ok(())
    }

    #[inline]
    fn start_field(&mut self) -> Result<(), EncodeError> {
        if !self.in_row {
            return Err(EncodeError::NotInRow);
        }
        if self.current_row_written >= self.current_row_expected {
            return Err(EncodeError::TooManyFields {
                expected: self.current_row_expected,
            });
        }
        Ok(())
    }

    #[inline]
    fn record_field(&mut self) {
        self.current_row_written += 1;
    }

    /// Encodes a SQL `NULL` field (`-1i32`).
    #[inline]
    pub fn write_null(&mut self) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(-1);
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `boolean`.
    #[inline]
    pub fn write_bool(&mut self, value: bool) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(1);
        self.buf.put_u8(u8::from(value));
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `smallint` (`int2`).
    #[inline]
    pub fn write_i16(&mut self, value: i16) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(2);
        self.buf.put_i16(value);
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `integer` (`int4`).
    #[inline]
    pub fn write_i32(&mut self, value: i32) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(4);
        self.buf.put_i32(value);
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `bigint` (`int8`).
    #[inline]
    pub fn write_i64(&mut self, value: i64) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(8);
        self.buf.put_i64(value);
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `real` (`float4`).
    #[inline]
    pub fn write_f32(&mut self, value: f32) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(4);
        self.buf.put_u32(value.to_bits());
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `double precision` (`float8`).
    #[inline]
    pub fn write_f64(&mut self, value: f64) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(8);
        self.buf.put_u64(value.to_bits());
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `text` / `varchar` UTF-8 string, replacing any NUL
    /// byte with U+FFFD without allocating on the clean fast path.
    #[inline]
    pub fn write_text(&mut self, value: &str) -> Result<(), EncodeError> {
        let bytes = value.as_bytes();
        if !bytes.contains(&0) {
            return self.write_bytea(bytes);
        }
        self.start_field()?;
        let total = sanitized_text_len(bytes)?;
        let len = i32::try_from(total).map_err(|_| EncodeError::ValueTooLarge { len: total })?;
        self.buf.put_i32(len);
        write_sanitized_text(&mut self.buf, bytes);
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `bytea` value.
    #[inline]
    pub fn write_bytea(&mut self, value: &[u8]) -> Result<(), EncodeError> {
        self.start_field()?;
        let len = i32::try_from(value.len())
            .map_err(|_| EncodeError::ValueTooLarge { len: value.len() })?;
        self.buf.put_i32(len);
        self.buf.extend_from_slice(value);
        self.record_field();
        Ok(())
    }

    /// Encodes a `serde::Serialize` value as PostgreSQL binary `jsonb` (version byte `0x01` + JSON).
    pub fn write_jsonb<T: Serialize>(&mut self, value: &T) -> Result<(), EncodeError> {
        let encoded = serde_json::to_vec(value)?;
        self.write_jsonb_raw(&encoded)
    }

    /// Encodes already-serialized JSON UTF-8 bytes as PostgreSQL binary `jsonb`,
    /// replacing raw `0x00` bytes and JSON-escaped `\u0000` sequences with U+FFFD
    /// without allocating on the clean fast path.
    #[inline]
    pub fn write_jsonb_raw(&mut self, json_bytes: &[u8]) -> Result<(), EncodeError> {
        self.start_field()?;
        if !json_may_contain_nul(json_bytes) {
            let total = json_bytes
                .len()
                .checked_add(1)
                .ok_or(EncodeError::ValueTooLarge {
                    len: json_bytes.len(),
                })?;
            let len =
                i32::try_from(total).map_err(|_| EncodeError::ValueTooLarge { len: total })?;
            self.buf.put_i32(len);
            self.buf.put_u8(PG_JSONB_BINARY_VERSION);
            self.buf.extend_from_slice(json_bytes);
            self.record_field();
            return Ok(());
        }
        let mut payload_len: usize = 0;
        let mut overflow = false;
        for_each_json_sanitized_chunk(json_bytes, |chunk| {
            match payload_len.checked_add(chunk.len()) {
                Some(next) => payload_len = next,
                None => overflow = true,
            }
        });
        if overflow {
            return Err(EncodeError::ValueTooLarge { len: usize::MAX });
        }
        let total = payload_len
            .checked_add(1)
            .ok_or(EncodeError::ValueTooLarge { len: payload_len })?;
        let len = i32::try_from(total).map_err(|_| EncodeError::ValueTooLarge { len: total })?;
        self.buf.put_i32(len);
        self.buf.put_u8(PG_JSONB_BINARY_VERSION);
        for_each_json_sanitized_chunk(json_bytes, |chunk| {
            self.buf.extend_from_slice(chunk);
        });
        self.record_field();
        Ok(())
    }

    /// Encodes a PostgreSQL `uuid`.
    #[inline]
    pub fn write_uuid(&mut self, value: &Uuid) -> Result<(), EncodeError> {
        self.start_field()?;
        self.buf.put_i32(16);
        self.buf.extend_from_slice(value.as_bytes());
        self.record_field();
        Ok(())
    }

    /// Encodes a `DateTime<Utc>` as PostgreSQL `timestamptz` (microseconds since 2000-01-01Z).
    #[inline]
    pub fn write_timestamptz(&mut self, value: &DateTime<Utc>) -> Result<(), EncodeError> {
        self.write_timestamptz_unix_micros(value.timestamp_micros())
    }

    /// Encodes Unix-epoch microseconds as PostgreSQL `timestamptz`.
    #[inline]
    pub fn write_timestamptz_unix_micros(&mut self, unix_micros: i64) -> Result<(), EncodeError> {
        self.start_field()?;
        let pg_micros = unix_micros
            .checked_sub(PG_EPOCH_UNIX_MICROS)
            .ok_or(EncodeError::TimestampOutOfRange)?;
        self.buf.put_i32(8);
        self.buf.put_i64(pg_micros);
        self.record_field();
        Ok(())
    }

    /// Encodes a 1-dimensional PostgreSQL `text[]` array (supporting `NULL` elements).
    pub fn write_text_array(&mut self, elements: &[Option<&str>]) -> Result<(), EncodeError> {
        self.start_field()?;
        let has_null = i32::from(elements.iter().any(Option::is_none));
        let dim_len = i32::try_from(elements.len()).map_err(|_| EncodeError::ValueTooLarge {
            len: elements.len(),
        })?;
        let mut total_bytes: usize = 20; // ndim + has_null + elem_oid + dim_len + lower_bound
        for elem in elements {
            total_bytes = total_bytes
                .checked_add(4)
                .ok_or(EncodeError::ValueTooLarge { len: usize::MAX })?;
            if let Some(s) = elem {
                let elem_len = sanitized_text_len(s.as_bytes())?;
                total_bytes = total_bytes
                    .checked_add(elem_len)
                    .ok_or(EncodeError::ValueTooLarge { len: usize::MAX })?;
            }
        }
        let field_len = i32::try_from(total_bytes)
            .map_err(|_| EncodeError::ValueTooLarge { len: total_bytes })?;

        self.buf.put_i32(field_len);
        self.buf.put_i32(1); // ndim = 1
        self.buf.put_i32(has_null); // flags (has NULLs)
        self.buf.put_i32(PG_TEXT_OID); // element type OID
        self.buf.put_i32(dim_len); // dimension length
        self.buf.put_i32(1); // lower bound = 1

        for elem in elements {
            match elem {
                Some(s) => {
                    let elem_len = sanitized_text_len(s.as_bytes())?;
                    let el_len = i32::try_from(elem_len)
                        .map_err(|_| EncodeError::ValueTooLarge { len: elem_len })?;
                    self.buf.put_i32(el_len);
                    write_sanitized_text(&mut self.buf, s.as_bytes());
                }
                None => self.buf.put_i32(-1),
            }
        }

        self.record_field();
        Ok(())
    }

    /// Appends the `-1i16` trailer, returns the immutable binary COPY buffer,
    /// and resets this encoder with a fresh 19-byte header for reuse.
    pub fn finish(&mut self) -> Result<Bytes, EncodeError> {
        self.finish_row()?;
        self.buf.extend_from_slice(&PG_BINARY_COPY_TRAILER);
        let out = self.buf.split().freeze();
        self.reset();
        Ok(out)
    }

    /// Discards any buffered rows and rewrites the 19-byte binary COPY header.
    pub fn reset(&mut self) {
        self.buf.clear();
        if self.buf.capacity() < self.initial_capacity {
            self.buf.reserve(self.initial_capacity);
        }
        self.buf.extend_from_slice(&PG_BINARY_COPY_HEADER);
        self.row_count = 0;
        self.in_row = false;
        self.current_row_expected = self.num_columns;
        self.current_row_written = 0;
    }
}

#[cfg(test)]
#[path = "encoder_tests.rs"]
mod encoder_tests;

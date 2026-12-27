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

//! PostgreSQL binary `COPY` field encoders driven by the declared CNPG column
//! type, so a transform's StarRocks-oriented push maps onto the CNPG schema.

use bytes::BytesMut;
use serviceradar_cnpg_copy::{PG_EPOCH_UNIX_MICROS, PgColumnType};

use super::formatters::{write_datetime_micros, write_f64, write_i64, write_u64, write_uuid_lower};
use super::pg_array::put_json_text_array;
use super::row_error::FieldFault;

type FieldResult = Result<(), FieldFault>;

#[inline]
fn put_len(buf: &mut BytesMut, len: usize) -> FieldResult {
    let len = i32::try_from(len).map_err(|_| FieldFault::OutOfRange)?;
    buf.extend_from_slice(&len.to_be_bytes());
    Ok(())
}

#[inline]
fn put_text_bytes(buf: &mut BytesMut, bytes: &[u8]) -> FieldResult {
    if bytes.contains(&0) {
        return Err(FieldFault::NulInText);
    }
    put_len(buf, bytes.len())?;
    buf.extend_from_slice(bytes);
    Ok(())
}

#[inline]
fn put_formatted_text(buf: &mut BytesMut, write: impl FnOnce(&mut BytesMut)) -> FieldResult {
    let len_at = buf.len();
    buf.extend_from_slice(&[0u8; 4]);
    write(buf);
    let len = buf.len() - len_at - 4;
    let len = i32::try_from(len).map_err(|_| FieldFault::OutOfRange)?;
    buf[len_at..len_at + 4].copy_from_slice(&len.to_be_bytes());
    Ok(())
}

#[inline]
fn put_fixed(buf: &mut BytesMut, bytes: &[u8]) {
    buf.extend_from_slice(&(bytes.len() as i32).to_be_bytes());
    buf.extend_from_slice(bytes);
}

/// Encodes SQL `NULL`.
#[inline]
pub(super) fn put_null(buf: &mut BytesMut) {
    buf.extend_from_slice(&(-1i32).to_be_bytes());
}

/// Encodes a UTF-8 string pushed for a column of type `ty`.
pub(super) fn put_str(buf: &mut BytesMut, ty: PgColumnType, value: &str) -> FieldResult {
    match ty {
        PgColumnType::Text => put_text_bytes(buf, value.as_bytes()),
        PgColumnType::Uuid => {
            let bytes = parse_uuid(value.as_bytes()).ok_or(FieldFault::TypeMismatch)?;
            put_fixed(buf, &bytes);
            Ok(())
        }
        _ => Err(FieldFault::TypeMismatch),
    }
}

/// Encodes a signed integer pushed for a column of type `ty`.
pub(super) fn put_int(buf: &mut BytesMut, ty: PgColumnType, value: i64) -> FieldResult {
    match ty {
        PgColumnType::SmallInt => {
            let v = i16::try_from(value).map_err(|_| FieldFault::OutOfRange)?;
            put_fixed(buf, &v.to_be_bytes());
        }
        PgColumnType::Integer => {
            let v = i32::try_from(value).map_err(|_| FieldFault::OutOfRange)?;
            put_fixed(buf, &v.to_be_bytes());
        }
        PgColumnType::BigInt => put_fixed(buf, &value.to_be_bytes()),
        PgColumnType::DoublePrecision => put_fixed(buf, &(value as f64).to_be_bytes()),
        PgColumnType::Text => put_formatted_text(buf, |b| write_i64(b, value))?,
        _ => return Err(FieldFault::TypeMismatch),
    }
    Ok(())
}

/// Encodes an unsigned integer pushed for a column of type `ty`.
pub(super) fn put_uint(buf: &mut BytesMut, ty: PgColumnType, value: u64) -> FieldResult {
    if ty == PgColumnType::Text {
        return put_formatted_text(buf, |b| write_u64(b, value));
    }
    let signed = i64::try_from(value).map_err(|_| FieldFault::OutOfRange)?;
    put_int(buf, ty, signed)
}

/// Encodes a float pushed for a column of type `ty`.
pub(super) fn put_float(buf: &mut BytesMut, ty: PgColumnType, value: f64) -> FieldResult {
    match ty {
        PgColumnType::DoublePrecision => put_fixed(buf, &value.to_be_bytes()),
        PgColumnType::Real => put_fixed(buf, &(value as f32).to_be_bytes()),
        PgColumnType::Text if value.is_finite() => {
            put_formatted_text(buf, |b| write_f64(b, value, b""))?;
        }
        PgColumnType::Text => put_null(buf),
        _ => return Err(FieldFault::TypeMismatch),
    }
    Ok(())
}

/// Encodes a boolean pushed for a column of type `ty`.
pub(super) fn put_bool(buf: &mut BytesMut, ty: PgColumnType, value: bool) -> FieldResult {
    match ty {
        PgColumnType::Boolean => put_fixed(buf, &[u8::from(value)]),
        PgColumnType::Text => put_text_bytes(buf, if value { b"true" } else { b"false" })?,
        _ => return Err(FieldFault::TypeMismatch),
    }
    Ok(())
}

/// Encodes Unix-epoch microseconds pushed for a column of type `ty`.
pub(super) fn put_timestamp(buf: &mut BytesMut, ty: PgColumnType, unix_micros: i64) -> FieldResult {
    match ty {
        PgColumnType::Timestamptz => {
            let pg = unix_micros
                .checked_sub(PG_EPOCH_UNIX_MICROS)
                .ok_or(FieldFault::OutOfRange)?;
            put_fixed(buf, &pg.to_be_bytes());
        }
        PgColumnType::Text => put_formatted_text(buf, |b| write_datetime_micros(b, unix_micros))?,
        _ => return Err(FieldFault::TypeMismatch),
    }
    Ok(())
}

/// Encodes raw UUID bytes pushed for a column of type `ty`.
pub(super) fn put_uuid(buf: &mut BytesMut, ty: PgColumnType, bytes: &[u8; 16]) -> FieldResult {
    match ty {
        PgColumnType::Uuid => put_fixed(buf, bytes),
        PgColumnType::Text => put_formatted_text(buf, |b| write_uuid_lower(b, bytes))?,
        _ => return Err(FieldFault::TypeMismatch),
    }
    Ok(())
}

/// Encodes pre-serialized JSON pushed for a column of type `ty`: `jsonb` gets
/// the binary version byte `0x01`, `text` gets the JSON text unchanged, and
/// `text[]` gets a binary array decoded from a JSON array of strings.
pub(super) fn put_json(buf: &mut BytesMut, ty: PgColumnType, raw_json: &str) -> FieldResult {
    let bytes = raw_json.as_bytes();
    match ty {
        PgColumnType::Jsonb => {
            if bytes.contains(&0) {
                return Err(FieldFault::NulInText);
            }
            put_len(buf, bytes.len() + 1)?;
            buf.extend_from_slice(&[1u8]);
            buf.extend_from_slice(bytes);
            Ok(())
        }
        PgColumnType::Text => put_text_bytes(buf, bytes),
        PgColumnType::TextArray => put_json_text_array(buf, bytes),
        _ => Err(FieldFault::TypeMismatch),
    }
}

fn parse_uuid(text: &[u8]) -> Option<[u8; 16]> {
    if text.len() != 36 {
        return None;
    }
    let mut out = [0u8; 16];
    let mut nibbles = 0usize;
    for (i, &c) in text.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if c != b'-' {
                return None;
            }
            continue;
        }
        let v = (c as char).to_digit(16)? as u8;
        out[nibbles / 2] |= if nibbles.is_multiple_of(2) { v << 4 } else { v };
        nibbles += 1;
    }
    Some(out)
}

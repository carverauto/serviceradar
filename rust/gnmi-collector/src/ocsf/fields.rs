// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Borrowed OTLP Common KeyValueList encoder. The same typed visitor measures
//! the message and emits it, so each length prefix precedes its payload and
//! the caller's buffer is untouched if the complete event would not fit.

use anyhow::{Result, ensure};
use prost::encoding::{
    WireType, bool as boolean, encode_key, encode_varint, encoded_len_varint, int64,
};

use super::MAX_EVENT_BYTES;
use crate::batch_wire::format_u64;

// All tags in common.v1.{KeyValueList,KeyValue,ArrayValue,AnyValue} fit one byte.
fn delimited_len(len: usize) -> usize {
    1 + encoded_len_varint(len as u64) + len
}

fn header(out: &mut Vec<u8>, tag: u32, len: usize) {
    encode_key(tag, WireType::LengthDelimited, out);
    encode_varint(len as u64, out);
}

pub(super) struct Fields<'a> {
    out: Option<&'a mut Vec<u8>>,
    len: usize,
}

fn measure(emit: &impl Fn(&mut Fields<'_>)) -> usize {
    let mut fields = Fields { out: None, len: 0 };
    emit(&mut fields);
    fields.len
}

pub(super) fn encode(out: &mut Vec<u8>, emit: impl Fn(&mut Fields<'_>)) -> Result<()> {
    let size = measure(&emit);
    ensure!(
        size <= MAX_EVENT_BYTES,
        "gNMI event exceeds {MAX_EVENT_BYTES} bytes"
    );
    out.reserve(size);
    let start = out.len();
    emit(&mut Fields {
        out: Some(out),
        len: 0,
    });
    debug_assert_eq!(out.len() - start, size);
    Ok(())
}

impl Fields<'_> {
    // A map wraps AnyValue in KeyValue. An array contains bare AnyValues.
    fn entry(&mut self, key: Option<&str>, len: usize, write: impl FnOnce(&mut Vec<u8>)) {
        let entry_len = match key {
            Some(k) => delimited_len(k.len()) + delimited_len(len),
            None => len,
        };
        self.len += delimited_len(entry_len);
        if let Some(out) = self.out.as_deref_mut() {
            header(out, 1, entry_len);
            if let Some(key) = key {
                header(out, 1, key.len());
                out.extend_from_slice(key.as_bytes());
                header(out, 2, len);
            }
            write(out);
        }
    }

    pub(super) fn number(&mut self, key: &str, value: i64) {
        self.entry(Some(key), int64::encoded_len(3, &value), |out| {
            int64::encode(3, &value, out);
        });
    }

    pub(super) fn unsigned(&mut self, key: &str, value: u64) {
        if let Ok(n) = i64::try_from(value) {
            self.number(key, n);
        } else {
            self.decimal(key, value);
        }
    }

    pub(super) fn decimal(&mut self, key: &str, value: u64) {
        let digits = value.checked_ilog10().unwrap_or(0) as usize + 1;
        self.entry(Some(key), delimited_len(digits), |out| {
            header(out, 1, digits);
            out.extend_from_slice(format_u64(value, &mut [0; 20]));
        });
    }

    pub(super) fn boolean(&mut self, key: &str, value: bool) {
        self.entry(Some(key), boolean::encoded_len(2, &value), |out| {
            boolean::encode(2, &value, out);
        });
    }

    pub(super) fn text(&mut self, key: &str, value: &str) {
        self.parts(key, &[value]);
    }

    pub(super) fn optional(&mut self, key: &str, value: Option<&str>) {
        match value {
            Some(text) => self.text(key, text),
            // The shared collector codec represents null as an empty AnyValue.
            None => self.entry(Some(key), 0, |_| {}),
        }
    }

    pub(super) fn parts(&mut self, key: &str, parts: &[&str]) {
        let len = parts.iter().map(|s| s.len()).sum();
        self.entry(Some(key), delimited_len(len), |out| {
            header(out, 1, len);
            for part in parts {
                out.extend_from_slice(part.as_bytes());
            }
        });
    }

    fn nested(&mut self, key: Option<&str>, tag: u32, emit: impl Fn(&mut Fields<'_>)) {
        let len = measure(&emit);
        self.entry(key, delimited_len(len), |out| {
            header(out, tag, len);
            emit(&mut Fields {
                out: Some(out),
                len: 0,
            });
        });
    }

    pub(super) fn object(&mut self, key: &str, emit: impl Fn(&mut Fields<'_>)) {
        self.nested(Some(key), 6, emit);
    }

    pub(super) fn array(&mut self, key: &str, emit: impl Fn(&mut Fields<'_>)) {
        self.nested(Some(key), 5, emit);
    }

    pub(super) fn object_item(&mut self, emit: impl Fn(&mut Fields<'_>)) {
        self.nested(None, 6, emit);
    }

    pub(super) fn text_item(&mut self, item: &str) {
        self.entry(None, delimited_len(item.len()), |out| {
            header(out, 1, item.len());
            out.extend_from_slice(item.as_bytes());
        });
    }
}

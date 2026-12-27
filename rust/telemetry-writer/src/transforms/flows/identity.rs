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

//! Flow record identity matching Elixir
//! `ServiceRadar.Analytics.StarRocks.Identity.hash_observation/1` and the
//! `FieldParser.parse_timestamp/1` instants it hashes.

use chrono::{DateTime, Datelike, Timelike, Utc};
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::transforms::ids::encode_hex_lower;

/// An Elixir `DateTime` in UTC: an instant plus the sub-second precision
/// `DateTime.to_string/1` prints.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ExDateTime {
    pub(super) unix_us: i64,
    pub(super) precision: u8,
}

impl ExDateTime {
    pub(super) const fn new(unix_us: i64, precision: u8) -> Self {
        Self { unix_us, precision }
    }

    /// `DateTime.to_string/1`: `YYYY-MM-DD HH:MM:SS[.f{precision}]Z`.
    pub(super) fn write_to(&self, out: &mut impl std::fmt::Write) -> bool {
        if (-62_167_219_200_000_000..253_402_300_800_000_000).contains(&self.unix_us) {
            let bytes = crate::arena::datetime_bytes(self.unix_us);
            let len = match self.precision {
                0 => 19,
                n => 20 + usize::from(n.min(6)),
            };
            let _ = out.write_str(std::str::from_utf8(&bytes[..len]).unwrap());
            return out.write_char('Z').is_ok();
        }
        let Some(dt) = DateTime::<Utc>::from_timestamp_micros(self.unix_us) else {
            return false;
        };
        let _ = write!(
            out,
            "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
            dt.year(),
            dt.month(),
            dt.day(),
            dt.hour(),
            dt.minute(),
            dt.second()
        );
        if self.precision > 0 {
            let mut frac = self.unix_us.rem_euclid(1_000_000) as u32;
            let mut digits = [b'0'; 6];
            for d in digits.iter_mut().rev() {
                *d = b'0' + (frac % 10) as u8;
                frac /= 10;
            }
            let prec = usize::from(self.precision.min(6));
            let frac_str = std::str::from_utf8(&digits[..prec]).unwrap_or("");
            let _ = out.write_char('.');
            let _ = out.write_str(frac_str);
        }
        let _ = out.write_char('Z');
        true
    }
}

/// `FieldParser.parse_timestamp/1` for an integer epoch.
pub(super) fn parse_epoch(ts: i128) -> Option<ExDateTime> {
    let (us, precision) = if ts > 1_000_000_000_000_000_000 {
        let seconds = match u64::try_from(ts) {
            Ok(ns) => i128::from(ns / 1_000_000_000),
            Err(_) => ts / 1_000_000_000,
        };
        (seconds.checked_mul(1_000_000)?, 0)
    } else if ts > 1_000_000_000_000 {
        (ts.checked_mul(1_000)?, 3)
    } else {
        (ts.checked_mul(1_000_000)?, 0)
    };
    let us = i64::try_from(us).ok()?;
    if !(-62_167_219_200_000_000..253_402_300_800_000_000).contains(&us) {
        DateTime::<Utc>::from_timestamp_micros(us)?;
    }
    Some(ExDateTime::new(us, precision))
}

/// `FieldParser.parse_timestamp/1` for an ISO 8601 string with an offset.
pub(super) fn parse_iso8601(s: &str) -> Option<ExDateTime> {
    let dt = DateTime::parse_from_rfc3339(s).ok()?;
    let time_part = s.get(10..).unwrap_or("");
    let precision = time_part
        .split_once('.')
        .map(|(_, frac)| frac.bytes().take_while(u8::is_ascii_digit).count())
        .unwrap_or(0)
        .min(6) as u8;
    Some(ExDateTime::new(dt.timestamp_micros(), precision))
}

/// `FieldParser.parse_timestamp/1` over a decoded JSON value; `None` where
/// Elixir falls back to the wall clock.
pub(super) fn parse_json_timestamp(v: &Value) -> Option<ExDateTime> {
    match v {
        Value::String(s) => parse_iso8601(s),
        Value::Number(n) => n
            .as_i64()
            .map(i128::from)
            .or_else(|| n.as_u64().map(i128::from))
            .and_then(parse_epoch),
        _ => None,
    }
}

/// One component of the hashed observation; `Nil` hashes as the empty string.
pub(super) enum Part<'a> {
    Nil,
    Str(&'a str),
    Int(i64),
    Unsigned(u64),
    Time(ExDateTime),
    Json(&'a Value),
}

impl Part<'_> {
    pub(super) fn opt_str(v: Option<&str>) -> Part<'_> {
        v.map_or(Part::Nil, Part::Str)
    }

    pub(super) fn nonzero(v: u64) -> Part<'static> {
        if v == 0 {
            Part::Nil
        } else {
            Part::Unsigned(v)
        }
    }

    pub(super) fn opt_time(v: Option<ExDateTime>) -> Part<'static> {
        v.map_or(Part::Nil, Part::Time)
    }

    #[inline(always)]
    fn write_to(&self, out: &mut impl std::fmt::Write) {
        match self {
            Part::Nil => {}
            Part::Str(s) => {
                let _ = out.write_str(s);
            }
            Part::Unsigned(i) if *i < 10 => {
                let _ = out.write_char(char::from(b'0' + *i as u8));
            }
            Part::Unsigned(i) => {
                let mut buf = [0; 20];
                let digits = crate::arena::decimal_bytes(*i, &mut buf);
                let _ = out.write_str(std::str::from_utf8(digits).unwrap());
            }
            Part::Int(i) => {
                let _ = write!(out, "{i}");
            }
            Part::Time(t) => {
                t.write_to(out);
            }
            Part::Json(v) => write_json_to_writer(v, out),
        }
    }
}

/// Elixir `to_string/1` of a decoded JSON scalar.
fn write_json_to_writer(v: &Value, out: &mut impl std::fmt::Write) {
    match v {
        Value::Null => {}
        Value::Bool(b) => {
            let _ = out.write_str(if *b { "true" } else { "false" });
        }
        Value::String(s) => {
            let _ = out.write_str(s);
        }
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                let _ = write!(out, "{i}");
            } else if let Some(u) = n.as_u64() {
                let _ = write!(out, "{u}");
            } else if let Some(f) = n.as_f64() {
                if f.fract() == 0.0 && f.abs() < 1e15 {
                    let _ = write!(out, "{f:.1}");
                } else {
                    let _ = write!(out, "{f}");
                }
            }
        }
        other => {
            let _ = write!(out, "{other}");
        }
    }
}

/// The 24 hashed fields in `Identity.hash_observation/1` order.
pub(super) const OBSERVATION_PARTS: usize = 24;

/// `"obs-"` followed by the first 32 lowercase hex digits of SHA-256 over the
/// parts joined with `|`.
pub(super) fn hash_observation(
    parts: &[Part<'_>; OBSERVATION_PARTS],
    writer: &mut String,
    out: &mut [u8; 36],
) {
    writer.clear();
    for (i, part) in parts.iter().enumerate() {
        if i > 0 {
            writer.push('|');
        }
        part.write_to(writer);
    }
    let digest = Sha256::digest(writer.as_bytes());
    out[..4].copy_from_slice(b"obs-");
    encode_hex_lower(&digest[..16], &mut out[4..36]);
}

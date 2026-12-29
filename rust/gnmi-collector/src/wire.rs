// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Inline slice protobuf wire decoder with 1-byte varint fast paths.

const MAX_TAG: u32 = (1 << 29) - 1;

pub(crate) struct Fields<'a>(pub(crate) &'a [u8]);

impl<'a> Fields<'a> {
    #[inline]
    pub(crate) fn next(&mut self) -> Result<Option<(u32, Field<'a>)>, &'static str> {
        let Some(&first) = self.0.first() else {
            return Ok(None);
        };
        let key = if first < 0x80 {
            self.0 = &self.0[1..];
            u64::from(first)
        } else {
            self.read_varint("invalid protobuf key")?
        };
        let tag = key >> 3;
        if tag == 0 || tag > u64::from(MAX_TAG) {
            return Err("invalid protobuf key");
        }
        let field = match key & 0x07 {
            0 => Field::Uint(self.read_varint_fast("invalid varint")?),
            1 => {
                let raw = self.take(8)?;
                Field::Fixed64(u64::from_le_bytes([
                    raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                ]))
            }
            2 => {
                let len = self.read_varint_fast("invalid length")?;
                let len = usize::try_from(len).map_err(|_| "invalid length")?;
                Field::Bytes(self.take(len)?)
            }
            3 | 4 => return Err("unsupported protobuf group"),
            5 => {
                let raw = self.take(4)?;
                Field::Fixed32(u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]))
            }
            _ => return Err("invalid protobuf key"),
        };
        Ok(Some((tag as u32, field)))
    }

    #[inline]
    fn read_varint_fast(&mut self, err: &'static str) -> Result<u64, &'static str> {
        let Some(&first) = self.0.first() else {
            return Err(err);
        };
        if first < 0x80 {
            self.0 = &self.0[1..];
            return Ok(u64::from(first));
        }
        self.read_varint(err)
    }

    #[inline]
    fn read_varint(&mut self, err: &'static str) -> Result<u64, &'static str> {
        let bytes = self.0;
        let mut value = 0u64;
        let mut shift = 0u32;
        let mut i = 0usize;
        while i < bytes.len() && i < 10 {
            let b = bytes[i];
            i += 1;
            if i == 10 && b > 0x01 {
                return Err(err);
            }
            value |= u64::from(b & 0x7f) << shift;
            if b < 0x80 {
                self.0 = &bytes[i..];
                return Ok(value);
            }
            shift += 7;
        }
        Err(err)
    }

    #[inline]
    fn take(&mut self, len: usize) -> Result<&'a [u8], &'static str> {
        let (data, tail) = self
            .0
            .split_at_checked(len)
            .ok_or("truncated protobuf field")?;
        self.0 = tail;
        Ok(data)
    }
}

#[derive(Clone, Copy)]
pub(crate) enum Field<'a> {
    Bytes(&'a [u8]),
    Uint(u64),
    Fixed64(u64),
    Fixed32(u32),
}

impl<'a> Field<'a> {
    #[inline]
    pub(crate) fn bytes(self) -> Result<&'a [u8], &'static str> {
        match self {
            Self::Bytes(bytes) => Ok(bytes),
            _ => Err("expected length-delimited field"),
        }
    }

    #[inline]
    pub(crate) fn uint(self) -> Result<u64, &'static str> {
        match self {
            Self::Uint(value) => Ok(value),
            _ => Err("expected varint"),
        }
    }

    #[inline]
    pub(crate) fn fixed64(self) -> Result<u64, &'static str> {
        match self {
            Self::Fixed64(v) => Ok(v),
            _ => Err("expected fixed64"),
        }
    }

    #[inline]
    pub(crate) fn fixed32(self) -> Result<u32, &'static str> {
        match self {
            Self::Fixed32(v) => Ok(v),
            _ => Err("expected fixed32"),
        }
    }
}

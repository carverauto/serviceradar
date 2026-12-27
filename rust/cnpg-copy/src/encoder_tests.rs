use bytes::Bytes;

use super::{EncodeError, PG_BINARY_COPY_HEADER, PG_BINARY_COPY_TRAILER, PgBinaryCopyEncoder};

struct Cursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    fn take(&mut self, n: usize) -> &'a [u8] {
        let slice = &self.bytes[self.pos..self.pos + n];
        self.pos += n;
        slice
    }

    fn read_i16(&mut self) -> i16 {
        i16::from_be_bytes(self.take(2).try_into().unwrap())
    }

    fn read_i32(&mut self) -> i32 {
        i32::from_be_bytes(self.take(4).try_into().unwrap())
    }

    fn read_bytes(&mut self) -> Option<&'a [u8]> {
        let len = self.read_i32();
        if len < 0 {
            None
        } else {
            Some(self.take(len as usize))
        }
    }
}

fn unwrap_single_row(buf: &Bytes) -> Cursor<'_> {
    assert_eq!(&buf[..19], &PG_BINARY_COPY_HEADER);
    assert_eq!(&buf[buf.len() - 2..], &PG_BINARY_COPY_TRAILER);
    let mut cur = Cursor::new(&buf[19..buf.len() - 2]);
    let _cols = cur.read_i16();
    cur
}

#[test]
fn write_text_replaces_nul_with_fffd_and_preserves_clean_text() {
    let mut enc = PgBinaryCopyEncoder::new(4, 256);
    enc.begin_row().unwrap();
    enc.write_text("clean-utf8-λ").unwrap();
    enc.write_text("a\0b").unwrap();
    enc.write_text("\0\0edge\0").unwrap();
    enc.write_bytea(b"raw\0bytes").unwrap();
    let payload = enc.finish().unwrap();

    let mut cur = unwrap_single_row(&payload);
    assert_eq!(cur.read_bytes(), Some("clean-utf8-λ".as_bytes()));
    assert_eq!(cur.read_bytes(), Some("a\u{FFFD}b".as_bytes()));
    assert_eq!(
        cur.read_bytes(),
        Some("\u{FFFD}\u{FFFD}edge\u{FFFD}".as_bytes())
    );
    assert_eq!(cur.read_bytes(), Some(b"raw\0bytes".as_slice()));
    assert_eq!(cur.pos, cur.bytes.len());
}

#[test]
fn write_jsonb_replaces_raw_and_escaped_nul_but_keeps_literal_backslash_u0000() {
    let mut enc = PgBinaryCopyEncoder::new(4, 512);
    enc.begin_row().unwrap();
    let raw_value = serde_json::json!({"k": "a\0b", "clean": "ok"});
    enc.write_jsonb(&raw_value).unwrap();
    enc.write_jsonb_raw(b"{\"a\":\"x\0y\",\"b\":\"x\\u0000y\"}")
        .unwrap();
    enc.write_jsonb_raw(br#"{"lit":"\\u0000"}"#).unwrap();
    enc.write_jsonb_raw(br#"{"odd":"\\\u0000"}"#).unwrap();
    let payload = enc.finish().unwrap();

    let mut cur = unwrap_single_row(&payload);
    let f0 = cur.read_bytes().unwrap();
    assert_eq!(f0[0], 1);
    let v0: serde_json::Value = serde_json::from_slice(&f0[1..]).unwrap();
    assert_eq!(v0, serde_json::json!({"k": "a\u{FFFD}b", "clean": "ok"}));

    let f1 = cur.read_bytes().unwrap();
    assert_eq!(f1[0], 1);
    assert_eq!(
        &f1[1..],
        "{\"a\":\"x\u{FFFD}y\",\"b\":\"x\u{FFFD}y\"}".as_bytes()
    );

    let f2 = cur.read_bytes().unwrap();
    assert_eq!(f2[0], 1);
    assert_eq!(&f2[1..], br#"{"lit":"\\u0000"}"#);

    let f3 = cur.read_bytes().unwrap();
    assert_eq!(f3[0], 1);
    assert_eq!(&f3[1..], "{\"odd\":\"\\\\\u{FFFD}\"}".as_bytes());
    assert_eq!(cur.pos, cur.bytes.len());
}

#[test]
fn write_text_array_replaces_nul_in_elements_and_keeps_nulls() {
    let mut enc = PgBinaryCopyEncoder::new(1, 256);
    enc.begin_row().unwrap();
    enc.write_text_array(&[Some("a\0b"), None, Some("clean"), Some("\0")])
        .unwrap();
    let payload = enc.finish().unwrap();

    let mut cur = unwrap_single_row(&payload);
    let arr_bytes = cur.read_bytes().unwrap();
    let mut arr = Cursor::new(arr_bytes);
    assert_eq!(arr.read_i32(), 1); // ndim
    assert_eq!(arr.read_i32(), 1); // has_null
    assert_eq!(arr.read_i32(), 25); // TEXT OID
    assert_eq!(arr.read_i32(), 4); // len
    assert_eq!(arr.read_i32(), 1); // lower bound
    assert_eq!(arr.read_bytes(), Some("a\u{FFFD}b".as_bytes()));
    assert_eq!(arr.read_bytes(), None);
    assert_eq!(arr.read_bytes(), Some(b"clean".as_slice()));
    assert_eq!(arr.read_bytes(), Some("\u{FFFD}".as_bytes()));
    assert_eq!(arr.pos, arr.bytes.len());
}

#[test]
fn sanitized_encoder_reuses_buffer_across_rows() {
    let mut enc = PgBinaryCopyEncoder::new(2, 128);
    enc.begin_row().unwrap();
    enc.write_text("first\0row").unwrap();
    enc.write_jsonb_raw(br#"{"v":"\u0000"}"#).unwrap();
    let first = enc.finish().unwrap();
    assert_eq!(enc.row_count(), 0);

    enc.begin_row().unwrap();
    enc.write_text("second").unwrap();
    enc.write_jsonb_raw(br#"{"v":"ok"}"#).unwrap();
    let second = enc.finish().unwrap();

    let mut c1 = unwrap_single_row(&first);
    assert_eq!(c1.read_bytes(), Some("first\u{FFFD}row".as_bytes()));
    let j1 = c1.read_bytes().unwrap();
    assert_eq!(&j1[1..], "{\"v\":\"\u{FFFD}\"}".as_bytes());

    let mut c2 = unwrap_single_row(&second);
    assert_eq!(c2.read_bytes(), Some(b"second".as_slice()));
    let j2 = c2.read_bytes().unwrap();
    assert_eq!(&j2[1..], br#"{"v":"ok"}"#);
    assert!(!matches!(
        enc.write_text("x"),
        Err(EncodeError::ValueTooLarge { .. })
    ));
}

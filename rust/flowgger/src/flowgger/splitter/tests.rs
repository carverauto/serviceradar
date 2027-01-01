use super::*;
use crate::flowgger::record::Record;
use std::io::{Cursor, ErrorKind};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::sync_channel;

#[derive(Clone)]
struct TestDecoder;

impl Decoder for TestDecoder {
    fn decode(&self, line: &str) -> Result<Record, &'static str> {
        if line == "BAD" {
            return Err("Decode error");
        }
        Ok(Record {
            ts: 1.0,
            hostname: "test".to_string(),
            remote_addr: None,
            facility: None,
            severity: None,
            appname: None,
            procid: None,
            msgid: None,
            msg: Some(line.to_string()),
            full_msg: None,
            sd: None,
        })
    }
}

#[derive(Clone)]
struct TestEncoder;

impl Encoder for TestEncoder {
    fn encode(&self, record: Record) -> Result<Vec<u8>, &'static str> {
        Ok(record.msg.unwrap_or_default().into_bytes())
    }
}

/// Infinite reader that fails the test if a splitter consumes more than `limit` bytes.
struct InfiniteReader {
    bytes_read: Arc<AtomicUsize>,
    hard_limit: usize,
}

impl io::Read for InfiniteReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let total = self.bytes_read.fetch_add(buf.len(), Ordering::Relaxed) + buf.len();
        assert!(
            total <= self.hard_limit,
            "splitter read {total} bytes, exceeding hard limit {}",
            self.hard_limit
        );
        buf.fill(b'a');
        Ok(buf.len())
    }
}

fn run_splitter<S: Splitter<R>, R: io::Read>(splitter: &S, reader: R) -> Vec<Vec<u8>> {
    let (tx, rx) = sync_channel(16);
    splitter.run(
        BufReader::new(reader),
        tx,
        Box::new(TestDecoder),
        Box::new(TestEncoder),
    );
    rx.try_iter().collect()
}

#[test]
fn line_splitter_forwards_bounded_frames_and_stops_on_oversized_stream() {
    let splitter = LineSplitter::new(16);
    let exact = "x".repeat(16);
    let input = format!("{exact}\nshort\r\n{}\nnever-reached\n", "y".repeat(17));
    let out = run_splitter(&splitter, Cursor::new(input.into_bytes()));
    assert_eq!(out, vec![exact.into_bytes(), b"short".to_vec()]);

    let bytes_read = Arc::new(AtomicUsize::new(0));
    let infinite = InfiniteReader {
        bytes_read: Arc::clone(&bytes_read),
        hard_limit: 16 * 1024,
    };
    let out = run_splitter(&splitter, infinite);
    assert!(out.is_empty());
    assert!(bytes_read.load(Ordering::Relaxed) <= 16 * 1024);
}

#[test]
fn nul_splitter_forwards_bounded_frames_and_stops_on_oversized_stream() {
    let splitter = NulSplitter::new(16);
    let exact = vec![b'x'; 16];
    let mut input = Vec::new();
    input.extend_from_slice(&exact);
    input.push(0);
    input.extend_from_slice(b"short\0");
    input.extend_from_slice(&vec![b'y'; 17]);
    input.push(0);
    input.extend_from_slice(b"never-reached\0");
    let out = run_splitter(&splitter, Cursor::new(input));
    assert_eq!(out, vec![exact, b"short".to_vec()]);

    let bytes_read = Arc::new(AtomicUsize::new(0));
    let infinite = InfiniteReader {
        bytes_read: Arc::clone(&bytes_read),
        hard_limit: 16 * 1024,
    };
    let out = run_splitter(&splitter, infinite);
    assert!(out.is_empty());
    assert!(bytes_read.load(Ordering::Relaxed) <= 16 * 1024);
}

#[test]
fn syslen_splitter_accepts_bounded_and_rejects_oversized_or_malformed_frames() {
    let splitter = SyslenSplitter::new(16);

    // Valid bounded frame followed by oversized frame; valid delivers, oversized closes cleanly.
    let valid_then_over = b"5 hello17 123456789012345675 never";
    assert_eq!(
        run_splitter(&splitter, Cursor::new(valid_then_over.as_slice())),
        vec![b"hello".to_vec()]
    );

    // Huge length prefix must be rejected before allocating or reading payload.
    let huge = b"999999999999 hello";
    assert!(run_splitter(&splitter, Cursor::new(huge.as_slice())).is_empty());

    // Header longer than 20 digits without space must be rejected cleanly.
    let long_header = b"1111111111111111111111111 ";
    assert!(run_splitter(&splitter, Cursor::new(long_header.as_slice())).is_empty());

    // Zero length and truncated header at EOF without space must be rejected cleanly.
    assert!(run_splitter(&splitter, Cursor::new(b"0 ".as_slice())).is_empty());
    assert!(run_splitter(&splitter, Cursor::new(b"12".as_slice())).is_empty());

    // Invalid UTF-8 payload must not panic; valid frame after it still delivers.
    let mut mixed = Vec::new();
    mixed.extend_from_slice(b"4 \xff\xfe\xfd\xfc");
    mixed.extend_from_slice(b"2 ok");
    assert_eq!(
        run_splitter(&splitter, Cursor::new(mixed)),
        vec![b"ok".to_vec()]
    );
}

#[test]
fn splitters_exit_cleanly_when_receiver_is_closed() {
    let (tx, rx) = sync_channel(1);
    drop(rx);
    LineSplitter::new(64).run(
        BufReader::new(Cursor::new(b"hello\n".as_slice())),
        tx.clone(),
        Box::new(TestDecoder),
        Box::new(TestEncoder),
    );
    NulSplitter::new(64).run(
        BufReader::new(Cursor::new(b"hello\0".as_slice())),
        tx.clone(),
        Box::new(TestDecoder),
        Box::new(TestEncoder),
    );
    SyslenSplitter::new(64).run(
        BufReader::new(Cursor::new(b"5 hello".as_slice())),
        tx,
        Box::new(TestDecoder),
        Box::new(TestEncoder),
    );
}

#[test]
fn read_bounded_until_retries_interrupted_without_losing_bytes() {
    struct InterruptingReader<'a> {
        data: &'a [u8],
        pos: usize,
        interrupted: bool,
    }
    impl io::Read for InterruptingReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if !self.interrupted && self.pos > 0 {
                self.interrupted = true;
                return Err(io::Error::new(ErrorKind::Interrupted, "retry"));
            }
            if self.pos >= self.data.len() {
                return Ok(0);
            }
            let take = 1.min(buf.len());
            buf[..take].copy_from_slice(&self.data[self.pos..self.pos + take]);
            self.pos += take;
            Ok(take)
        }
    }

    let mut reader = BufReader::new(InterruptingReader {
        data: b"abc\n",
        pos: 0,
        interrupted: false,
    });
    let mut buf = Vec::new();
    let result = read_bounded_until(&mut reader, b'\n', 8, &mut buf).unwrap();
    assert!(matches!(result, BoundedRead::Delimited));
    assert_eq!(buf, b"abc");
}

#[test]
fn log_preview_truncates_on_utf8_boundary() {
    let text = "é".repeat(MAX_LOG_PREVIEW_BYTES);
    let preview = log_preview(&text);
    assert!(preview.len() <= MAX_LOG_PREVIEW_BYTES);
    assert!(str::from_utf8(preview.as_bytes()).is_ok());
    assert_eq!(log_preview("short"), "short");
}

use super::{
    BoundedRead, DEFAULT_MAX_MESSAGE_BYTES, HandleError, Splitter, handle_line, log_preview,
    read_bounded_until,
};
use crate::flowgger::decoder::Decoder;
use crate::flowgger::encoder::Encoder;
use std::io::{BufRead, BufReader, Read, Write, stderr};
use std::str;
use std::sync::mpsc::SyncSender;

/// Maximum number of ASCII digits in a 64-bit octet-counting length prefix.
const MAX_MSGLEN_HEADER_BYTES: usize = 20;

pub struct SyslenSplitter {
    max_message_bytes: usize,
}

impl SyslenSplitter {
    pub fn new(max_message_bytes: usize) -> Self {
        assert!(max_message_bytes > 0, "max_message_bytes must be positive");
        Self { max_message_bytes }
    }
}

impl Default for SyslenSplitter {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_MESSAGE_BYTES)
    }
}

impl<T: Read> Splitter<T> for SyslenSplitter {
    fn run(
        &self,
        mut buf_reader: BufReader<T>,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder>,
        encoder: Box<dyn Encoder>,
    ) {
        let mut header = Vec::new();
        let mut buffer = Vec::new();
        loop {
            let size = match read_msglen(&mut buf_reader, &mut header) {
                Ok(Some(size)) => size,
                Ok(None) => return,
                Err(e) => {
                    let _ = writeln!(stderr(), "{e}");
                    return;
                }
            };
            if size == 0 {
                let _ = writeln!(stderr(), "Invalid zero message length; closing connection");
                return;
            }
            if size > self.max_message_bytes {
                let _ = writeln!(
                    stderr(),
                    "Message exceeded input.max_message_bytes={}; closing connection",
                    self.max_message_bytes
                );
                return;
            }
            buffer.resize(size, 0);
            if let Err(e) = buf_reader.read_exact(&mut buffer) {
                let _ = writeln!(stderr(), "{e}");
                return;
            }

            let line = match str::from_utf8(&buffer) {
                Ok(line) => line,
                Err(_) => {
                    let _ = writeln!(stderr(), "Invalid UTF-8 input");
                    continue;
                }
            };

            match handle_line(line, &tx, decoder.as_ref(), encoder.as_ref()) {
                Ok(()) => {}
                Err(HandleError::Message(e)) => {
                    let _ = writeln!(stderr(), "{e}: [{}]", log_preview(line.trim()));
                }
                Err(HandleError::ChannelClosed) => return,
            }
        }
    }
}

fn read_msglen(
    reader: &mut dyn BufRead,
    header: &mut Vec<u8>,
) -> Result<Option<usize>, &'static str> {
    match read_bounded_until(reader, b' ', MAX_MSGLEN_HEADER_BYTES, header) {
        Ok(BoundedRead::Eof) => return Ok(None),
        Ok(BoundedRead::Delimited) => {}
        Ok(BoundedRead::TooLong) => {
            return Err("Message length header exceeded maximum length; closing connection");
        }
        Ok(BoundedRead::EofFrame) | Err(_) => return Err("Can't read message's length"),
    }
    if header.is_empty() || !header.iter().all(u8::is_ascii_digit) {
        return Err("Invalid message length. Disable framing, maybe?");
    }
    let nbytes_s = match str::from_utf8(header) {
        Err(_) => return Err("Invalid or missing message length. Disable framing, maybe?"),
        Ok(nbytes_s) => nbytes_s,
    };
    let nbytes: usize = match nbytes_s.parse() {
        Err(_) => return Err("Invalid message length. Disable framing, maybe?"),
        Ok(nbytes) => nbytes,
    };
    Ok(Some(nbytes))
}

use super::{
    BoundedRead, DEFAULT_MAX_MESSAGE_BYTES, HandleError, Splitter, handle_line, log_preview,
    read_bounded_until,
};
use crate::flowgger::decoder::Decoder;
use crate::flowgger::encoder::Encoder;
use std::io::{BufReader, ErrorKind, Read, Write, stderr};
use std::str;
use std::sync::mpsc::SyncSender;

pub struct LineSplitter {
    max_message_bytes: usize,
}

impl LineSplitter {
    pub fn new(max_message_bytes: usize) -> Self {
        assert!(max_message_bytes > 0, "max_message_bytes must be positive");
        Self { max_message_bytes }
    }
}

impl Default for LineSplitter {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_MESSAGE_BYTES)
    }
}

impl<T: Read> Splitter<T> for LineSplitter {
    fn run(
        &self,
        mut buf_reader: BufReader<T>,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder>,
        encoder: Box<dyn Encoder>,
    ) {
        let mut buf = Vec::new();
        loop {
            match read_bounded_until(&mut buf_reader, b'\n', self.max_message_bytes, &mut buf) {
                Ok(BoundedRead::Eof) => return,
                Ok(BoundedRead::TooLong) => {
                    let _ = writeln!(
                        stderr(),
                        "Message exceeded input.max_message_bytes={}; closing connection",
                        self.max_message_bytes
                    );
                    return;
                }
                Ok(BoundedRead::Delimited | BoundedRead::EofFrame) => {}
                Err(e) => match e.kind() {
                    ErrorKind::WouldBlock | ErrorKind::TimedOut => {
                        let _ = writeln!(
                            stderr(),
                            "Client hasn't sent any data for a while - Closing \
                             idle connection"
                        );
                        return;
                    }
                    _ => return,
                },
            }
            if buf.ends_with(b"\r") {
                buf.pop();
            }
            let line = match str::from_utf8(&buf) {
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

use super::{
    BoundedRead, DEFAULT_MAX_MESSAGE_BYTES, HandleError, Splitter, handle_line, log_preview,
    read_bounded_until,
};
use crate::flowgger::decoder::Decoder;
use crate::flowgger::encoder::Encoder;
use std::io::{BufReader, ErrorKind, Read, Write, stderr};
use std::str;
use std::sync::mpsc::SyncSender;

pub struct NulSplitter {
    max_message_bytes: usize,
}

impl NulSplitter {
    pub fn new(max_message_bytes: usize) -> Self {
        assert!(max_message_bytes > 0, "max_message_bytes must be positive");
        Self { max_message_bytes }
    }
}

impl Default for NulSplitter {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_MESSAGE_BYTES)
    }
}

impl<T: Read> Splitter<T> for NulSplitter {
    fn run(
        &self,
        mut buf_reader: BufReader<T>,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder>,
        encoder: Box<dyn Encoder>,
    ) {
        let mut buf = Vec::new();
        loop {
            match read_bounded_until(&mut buf_reader, 0, self.max_message_bytes, &mut buf) {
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
            let line = match str::from_utf8(&buf) {
                Err(_) => {
                    let _ = writeln!(stderr(), "Invalid UTF-8 input");
                    continue;
                }
                Ok(line) => line,
            };
            match handle_line(line, &tx, decoder.as_ref(), encoder.as_ref()) {
                Ok(()) => {}
                Err(HandleError::Message(e)) => {
                    let trimmed = line.trim();
                    if !trimmed.is_empty() {
                        let _ = writeln!(stderr(), "{e}: [{}]", log_preview(trimmed));
                    }
                }
                Err(HandleError::ChannelClosed) => return,
            }
        }
    }
}

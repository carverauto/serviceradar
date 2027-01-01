#[cfg(feature = "capnp-recompile")]
mod capnp_splitter;
mod line_splitter;
mod nul_splitter;
mod syslen_splitter;

#[cfg(feature = "capnp-recompile")]
pub use self::capnp_splitter::CapnpSplitter;
pub use self::line_splitter::LineSplitter;
pub use self::nul_splitter::NulSplitter;
pub use self::syslen_splitter::SyslenSplitter;

use crate::flowgger::config::Config;
use crate::flowgger::decoder::Decoder;
use crate::flowgger::encoder::Encoder;
use std::io::{self, BufRead, BufReader};
use std::sync::mpsc::SyncSender;

/// Default maximum ingress frame/message size (256 KiB) for TCP, TLS, and stdin splitters.
pub const DEFAULT_MAX_MESSAGE_BYTES: usize = 262_144;
const MAX_LOG_PREVIEW_BYTES: usize = 256;

pub trait Splitter<T> {
    fn run(
        &self,
        buf_reader: BufReader<T>,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder>,
        encoder: Box<dyn Encoder>,
    );
}

/// Parses `input.max_message_bytes`, defaulting to [`DEFAULT_MAX_MESSAGE_BYTES`].
/// Panics at startup if set to a non-positive or non-integer value.
pub(crate) fn parse_max_message_bytes(config: &Config) -> usize {
    match config.lookup("input.max_message_bytes") {
        None => DEFAULT_MAX_MESSAGE_BYTES,
        Some(value) => match value.as_integer().and_then(|n| usize::try_from(n).ok()) {
            Some(n) if n > 0 => n,
            _ => panic!("input.max_message_bytes must be a positive integer"),
        },
    }
}

pub(crate) enum BoundedRead {
    /// Delimiter was encountered within `max_bytes` payload bytes (delimiter consumed, excluded from `buf`).
    Delimited,
    /// EOF was reached after reading 1..=`max_bytes` bytes with no delimiter.
    EofFrame,
    /// EOF was reached with no bytes read.
    Eof,
    /// More than `max_bytes` payload bytes were encountered before the delimiter.
    TooLong,
}

/// Reads from `reader` into `buf` up to `delim` without buffering more than `max_bytes` payload bytes.
pub(crate) fn read_bounded_until<R: BufRead + ?Sized>(
    reader: &mut R,
    delim: u8,
    max_bytes: usize,
    buf: &mut Vec<u8>,
) -> io::Result<BoundedRead> {
    buf.clear();
    loop {
        let available = match reader.fill_buf() {
            Ok([]) => {
                return Ok(if buf.is_empty() {
                    BoundedRead::Eof
                } else {
                    BoundedRead::EofFrame
                });
            }
            Ok(available) => available,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        };

        let remaining = max_bytes.saturating_sub(buf.len());
        if let Some(pos) = available.iter().position(|&b| b == delim) {
            if pos > remaining {
                return Ok(BoundedRead::TooLong);
            }
            push_capped(buf, &available[..pos], max_bytes);
            reader.consume(pos + 1);
            return Ok(BoundedRead::Delimited);
        }

        if available.len() > remaining {
            return Ok(BoundedRead::TooLong);
        }
        let len = available.len();
        push_capped(buf, available, max_bytes);
        reader.consume(len);
    }
}

/// Appends `chunk` (which the caller guarantees fits within `max_bytes`) without letting `buf`
/// double its allocation past `max_bytes`.
pub(crate) fn push_capped(buf: &mut Vec<u8>, chunk: &[u8], max_bytes: usize) {
    let needed = buf.len() + chunk.len();
    if buf.capacity() < needed {
        let target = buf.capacity().saturating_mul(2).max(needed).min(max_bytes);
        buf.reserve_exact(target - buf.len());
    }
    buf.extend_from_slice(chunk);
}

pub(crate) fn log_preview(input: &str) -> &str {
    if input.len() <= MAX_LOG_PREVIEW_BYTES {
        return input;
    }
    let mut end = MAX_LOG_PREVIEW_BYTES;
    while !input.is_char_boundary(end) {
        end -= 1;
    }
    &input[..end]
}

pub(crate) enum HandleError {
    Message(&'static str),
    ChannelClosed,
}

pub(crate) fn handle_line(
    line: &str,
    tx: &SyncSender<Vec<u8>>,
    decoder: &dyn Decoder,
    encoder: &dyn Encoder,
) -> Result<(), HandleError> {
    let decoded = decoder.decode(line).map_err(HandleError::Message)?;
    let reencoded = encoder.encode(decoded).map_err(HandleError::Message)?;
    tx.send(reencoded).map_err(|_| HandleError::ChannelClosed)
}

#[cfg(test)]
mod tests;

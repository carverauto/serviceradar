//! One-byte digest length, optional rule digest, then one OTLP request.
//! The empty digest identifies a batch with no active ruleset.

use super::otlp::ExportLogsServiceRequest;
use prost::Message;

pub(crate) fn encode(
    digest: &str,
    request: &ExportLogsServiceRequest,
) -> Result<Vec<u8>, &'static str> {
    let length = u8::try_from(digest.len()).or(Err("The Zen ruleset digest is too long"))?;
    let mut frame = Vec::with_capacity(1 + digest.len() + request.encoded_len());
    frame.push(length);
    frame.extend_from_slice(digest.as_bytes());
    request.encode_raw(&mut frame);
    Ok(frame)
}

/// The ruleset digest and serialized request of a frame.
pub(crate) fn decode(frame: &[u8]) -> Result<(&str, &[u8]), &'static str> {
    const MALFORMED: &str = "A normalized record frame is malformed";
    let (length, rest) = frame.split_first().ok_or(MALFORMED)?;
    let (digest, request) = rest
        .split_at_checked(usize::from(*length))
        .ok_or(MALFORMED)?;
    // Every nonempty ExportLogsServiceRequest emitted here starts with
    // resource_logs (field 1, wire type 2). Reject other encoder frames.
    if request.first() != Some(&0x0a) {
        return Err(MALFORMED);
    }
    Ok((std::str::from_utf8(digest).or(Err(MALFORMED))?, request))
}

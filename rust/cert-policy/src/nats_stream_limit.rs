//! Size limit for the telemetry stream that several collectors share.
//!
//! All streams of a NATS server share one store. A stream without a size limit
//! fills it, and the server then refuses new messages for every stream. A
//! collector that creates or finds such a stream therefore limits it.

use async_nats::jetstream;
use async_nats::jetstream::stream::Config;
use std::ffi::OsString;

type Error = Box<dyn std::error::Error + Send + Sync>;

/// Limit for a stream that has none when the operator sets no size: the size of
/// the `events` stream in the packaged `jetstream-sizes.env` (2 GiB).
pub const DEFAULT_MAX_BYTES: i64 = 2 * 1024 * 1024 * 1024;

/// A component that manages a stream's configuration claims it under this key.
const OWNER_METADATA_KEY: &str = "serviceradar.owner";

/// `SERVICERADAR_JS_<STREAM>_MAX_BYTES`, with every character of the stream name
/// that is not alphanumeric replaced by `_`.
pub fn max_bytes_var(stream: &str) -> String {
    let stream: String = stream
        .chars()
        .map(|c| match c {
            c if c.is_ascii_alphanumeric() => c.to_ascii_uppercase(),
            _ => '_',
        })
        .collect();
    format!("SERVICERADAR_JS_{stream}_MAX_BYTES")
}

/// The size the operator set for `stream`. An empty variable counts as unset.
/// Any other value that is not a positive integer is an error, so that startup
/// fails instead of ignoring it.
pub fn configured_max_bytes(
    stream: &str,
    env: impl Fn(&str) -> Option<OsString>,
) -> Result<Option<i64>, Error> {
    let name = max_bytes_var(stream);
    let Some(raw) = env(&name) else {
        return Ok(None);
    };
    let text = raw.to_string_lossy();
    let text = text.trim();
    if text.is_empty() {
        return Ok(None);
    }
    match text.parse() {
        Ok(size) if size > 0 => Ok(Some(size)),
        _ => Err(format!("{name} must be a positive integer, got {text:?}").into()),
    }
}

/// The limit to set on an existing stream, or `None` to leave it as it is.
fn new_limit(stream: &Config, configured: Option<i64>) -> Option<i64> {
    if stream.metadata.contains_key(OWNER_METADATA_KEY) {
        return None;
    }
    match configured {
        Some(size) => (stream.max_bytes != size).then_some(size),
        None => (stream.max_bytes <= 0).then_some(DEFAULT_MAX_BYTES),
    }
}

/// Sets the size limit of the stream `name` when it needs one: the configured
/// size, or [`DEFAULT_MAX_BYTES`] for a stream without any limit. A stream that
/// another component has claimed keeps its limits. Returns a description of the
/// change, if there was one.
///
/// The caller can go on after an error: the stream works as it did before.
pub async fn limit_stream(
    js: &jetstream::Context,
    name: &str,
    configured: Option<i64>,
) -> Result<Option<String>, Error> {
    let mut stream = js.get_stream(name).await?;
    let info = stream.info().await?;
    let Some(limit) = new_limit(&info.config, configured) else {
        return Ok(None);
    };
    let (before, stored) = (info.config.max_bytes, info.state.bytes);
    let config = Config {
        max_bytes: limit,
        ..info.config.clone()
    };
    js.update_stream(config).await.map_err(|err| {
        format!(
            "stream '{name}' keeps max_bytes={before}, because {limit} was refused: {err}. \
             Without a limit it can fill the NATS store and block every other stream. \
             Check {} and the server's max_file_store",
            max_bytes_var(name)
        )
    })?;
    let deleted = if stored > limit.unsigned_abs() {
        "; its oldest messages were deleted to fit"
    } else {
        ""
    };
    Ok(Some(format!(
        "stream '{name}' max_bytes: before={before} after={limit} stored={stored}{deleted}"
    )))
}

#[cfg(test)]
#[path = "nats_stream_limit_tests.rs"]
mod tests;

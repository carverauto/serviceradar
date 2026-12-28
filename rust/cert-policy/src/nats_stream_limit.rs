//! Size limit for the telemetry stream that several collectors share.
//!
//! All streams of a NATS server share one store. A stream without a size limit
//! fills it, and the server then refuses new messages for every stream. A
//! collector that creates or finds such a stream therefore limits it.

use crate::nats_stream;
use async_nats::jetstream;
use async_nats::jetstream::context::CreateStreamErrorKind;
use async_nats::jetstream::stream::Config;
use std::ffi::OsString;
use std::fmt;

type Error = Box<dyn std::error::Error + Send + Sync>;

/// Explicit broker refusal to create a missing stream (for example, when its
/// reservation exceeds `max_file_store` or the stream configuration is invalid).
#[derive(Debug)]
pub struct StreamCreateRefused(pub String);

impl fmt::Display for StreamCreateRefused {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for StreamCreateRefused {}

/// Limit for a stream that has none when the operator sets no size: the size of
/// the `events` stream in the packaged `jetstream-sizes.env` (2 GiB).
pub const DEFAULT_MAX_BYTES: i64 = 2 * 1024 * 1024 * 1024;

/// A component that manages a stream's configuration claims it under this key.
pub const OWNER_METADATA_KEY: &str = "serviceradar.owner";

/// `SERVICERADAR_JS_<STREAM>_MAX_BYTES`, with every character of the stream name
/// that is not alphanumeric replaced by `_`.
pub fn max_bytes_var(stream: &str) -> String {
    stream_env_var(stream, "MAX_BYTES")
}

/// Name of the stream-specific sizing variable for this suffix.
pub fn stream_env_var(stream: &str, suffix: &str) -> String {
    let stream: String = stream
        .chars()
        .map(|c| match c {
            c if c.is_ascii_alphanumeric() => c.to_ascii_uppercase(),
            _ => '_',
        })
        .collect();
    format!("SERVICERADAR_JS_{stream}_{suffix}")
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
    if raw.is_empty() {
        return Ok(None);
    }
    let text = raw.to_string_lossy();
    match text.trim().parse() {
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

/// A warning is nonfatal only for a stream that can accept the published subjects.
pub enum StreamSetup {
    Unchanged,
    Resized(String),
    Warning(String),
}

/// Create or join a shared stream without claiming it. Keep subject setup
/// separate from resizing: a refused reservation must not prevent a collector
/// from using an existing stream.
pub async fn ensure_shared_stream(
    js: &jetstream::Context,
    name: &str,
    subjects: Vec<String>,
    replicas: usize,
    configured: Option<i64>,
) -> Result<StreamSetup, Error> {
    let _guard = nats_stream::reconciliation_guard().await;
    let create = Config {
        name: name.into(),
        subjects: subjects.clone(),
        storage: jetstream::stream::StorageType::File,
        num_replicas: replicas,
        max_bytes: configured.unwrap_or(DEFAULT_MAX_BYTES),
        ..Default::default()
    };
    let mut stream = js.get_or_create_stream(create).await.map_err(|err| -> Error {
        let message =
            format!("stream '{name}' for subject(s) {subjects:?} could not be created: {err}");
        if matches!(err.kind(), CreateStreamErrorKind::JetStream(_)) {
            Box::new(StreamCreateRefused(message))
        } else {
            message.into()
        }
    })?;

    // Read the broker's current config, including claims from other processes.
    let current = &stream.info().await?.config;
    let mut updated = current.clone();
    for subject in &subjects {
        // Adding a literal under an existing wildcard is a rejected overlap.
        if !updated
            .subjects
            .iter()
            .any(|s| nats_stream::covers(s, subject))
        {
            updated.subjects.push(subject.clone());
        }
    }
    if !current.metadata.contains_key(OWNER_METADATA_KEY) {
        updated.num_replicas = replicas;
    }
    if updated.subjects != current.subjects || updated.num_replicas != current.num_replicas {
        match js.update_stream(updated).await {
            Ok(_) => {}
            Err(err) if nats_stream::update_refused(&err) => {
                nats_stream::require_stream_covers(js, name, &subjects).await?;
                return Ok(StreamSetup::Warning(format!(
                    "stream '{name}' configuration is managed elsewhere (update: {err}), using it as it is"
                )));
            }
            Err(err) => return Err(err.into()),
        }
    }

    // Never resize from the snapshot used to join. Another process can own
    // the stream by now, or have added more subjects and metadata.
    if new_limit(current, configured).is_none() {
        return Ok(StreamSetup::Unchanged);
    }
    let info = stream.info().await?;
    let Some(limit) = new_limit(&info.config, configured) else {
        return Ok(StreamSetup::Unchanged);
    };
    let (before, stored) = (info.config.max_bytes, info.state.bytes);
    let config = Config {
        max_bytes: limit,
        ..info.config.clone()
    };
    if let Err(err) = js.update_stream(config).await {
        return Ok(StreamSetup::Warning(format!(
            "stream '{name}' keeps max_bytes={before}, because {limit} was refused: {err}. \
             Without a limit it can fill the NATS store and block every other stream. \
             Check {} and the server's max_file_store",
            max_bytes_var(name)
        )));
    }
    let deleted = if stored > limit.unsigned_abs() {
        "; its oldest messages were deleted to fit"
    } else {
        ""
    };
    Ok(StreamSetup::Resized(format!(
        "stream '{name}' max_bytes: before={before} after={limit} stored={stored}{deleted}"
    )))
}

#[cfg(test)]
#[path = "nats_stream_limit_tests.rs"]
mod tests;

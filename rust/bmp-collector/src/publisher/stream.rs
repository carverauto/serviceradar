use crate::config::Config;
use anyhow::{Context, Result};
use async_nats::jetstream::ErrorCode;
use async_nats::jetstream::context::{
    CreateStreamError, CreateStreamErrorKind, GetStreamError, GetStreamErrorKind,
};
use async_nats::jetstream::{
    self,
    stream::{DiscardPolicy, RetentionPolicy, StorageType},
};
use log::{debug, info, warn};
use serviceradar_cert_policy::nats_stream;
use std::collections::HashMap;
use std::time::Duration;

#[cfg(test)]
mod tests;

/// Stream metadata key recording which component owns the shape of a multi-owner
/// stream (`events`, `flows`, `ARANCINI_CAUSAL`).
const OWNER_METADATA_KEY: &str = "serviceradar.owner";
/// The claim bmp-collector writes on its stream. It overrides an `event-writer`
/// claim and claims a legacy stream with no metadata.
const OWNER: &str = "bmp-collector";

/// The parts of a stream's shape that bmp-collector owns and reconciles.
#[derive(Debug, Clone, PartialEq, Eq)]
struct StreamShape {
    owner: Option<String>,
    max_bytes: i64,
    num_replicas: usize,
    discard: DiscardPolicy,
    max_age: Duration,
}

impl StreamShape {
    fn of(cfg: &jetstream::stream::Config) -> Self {
        Self {
            owner: cfg.metadata.get(OWNER_METADATA_KEY).cloned(),
            max_bytes: cfg.max_bytes,
            num_replicas: cfg.num_replicas,
            discard: cfg.discard,
            max_age: cfg.max_age,
        }
    }
}

impl std::fmt::Display for StreamShape {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "owner={} max_bytes={} replicas={} discard={:?} max_age={}s",
            self.owner.as_deref().unwrap_or("<none>"),
            self.max_bytes,
            self.num_replicas,
            self.discard,
            self.max_age.as_secs()
        )
    }
}

/// A stream update that claims and reconciles an existing stream.
#[derive(Debug)]
struct StreamReconcile {
    config: jetstream::stream::Config,
    before: StreamShape,
    after: StreamShape,
}

/// The config bmp-collector creates its stream with when it is absent: claimed, at
/// the configured size, replicas, age, and explicit discard policy.
fn desired_stream_config(config: &Config) -> jetstream::stream::Config {
    jetstream::stream::Config {
        name: config.stream_name.clone(),
        subjects: config.stream_subjects_resolved(),
        storage: StorageType::File,
        max_bytes: config.stream_max_bytes,
        max_age: config.stream_max_age(),
        num_replicas: config.stream_replicas,
        discard: config.stream_discard_policy,
        metadata: HashMap::from([(OWNER_METADATA_KEY.to_string(), OWNER.to_string())]),
        ..Default::default()
    }
}

/// Decides how to claim and reconcile an existing stream. bmp-collector owns
/// `ARANCINI_CAUSAL` while it runs, so it always writes its claim (whatever claim, if
/// any, the stream carries), keeps the union of existing and required subjects, and
/// sets `max_bytes` and `num_replicas` to the configured values. The stream is a
/// discard-new buffer by default; incoming messages fail when full. Operators can
/// explicitly choose discard-old. `max_age` is bounded by [`bounded_max_age`]. Every
/// other setting, including other metadata keys, is left as found. Returns `None` when
/// the stream already matches.
fn plan_stream_reconcile(
    existing: &jetstream::stream::Config,
    config: &Config,
) -> Option<StreamReconcile> {
    let mut desired = existing.clone();

    for subject in config.stream_subjects_resolved() {
        if !desired.subjects.contains(&subject) {
            desired.subjects.push(subject);
        }
    }

    desired
        .metadata
        .insert(OWNER_METADATA_KEY.to_string(), OWNER.to_string());
    desired.max_bytes = config.stream_max_bytes;
    desired.num_replicas = config.stream_replicas;
    desired.discard = config.stream_discard_policy;
    desired.max_age = bounded_max_age(existing.max_age, config.stream_max_age());

    if desired == *existing {
        return None;
    }

    Some(StreamReconcile {
        before: StreamShape::of(existing),
        after: StreamShape::of(&desired),
        config: desired,
    })
}

/// The configured age is a ceiling on an existing stream's `max_age`. An unlimited
/// (zero) or longer age is lowered to it: it bounds how long a full discard-new stream
/// rejects publishes before expiry frees space. A shorter age is a stricter bound an
/// operator chose, and is kept.
fn bounded_max_age(existing: Duration, ceiling: Duration) -> Duration {
    if existing.is_zero() {
        ceiling
    } else {
        existing.min(ceiling)
    }
}

/// Refuses to write a discard-new, limits-retained stream without an age limit.
/// Acknowledgement does not remove limits-retained records, so once such a stream is
/// full, every publish fails until an operator frees space.
fn ensure_bounded_age(stream: &jetstream::stream::Config) -> Result<()> {
    if stream.discard == DiscardPolicy::New
        && stream.retention == RetentionPolicy::Limits
        && stream.max_age.is_zero()
    {
        anyhow::bail!(
            "refusing to write JetStream stream {} with discard-new, limits retention and no max_age: it would never free space once full",
            stream.name
        );
    }
    Ok(())
}

pub(super) async fn ensure_stream(config: &Config, js: &jetstream::Context) -> Result<()> {
    // Two passes: a stream created by another component between our lookup and our
    // create is claimed and reconciled on the second pass.
    for _ in 0..2 {
        match js.get_stream(&config.stream_name).await {
            Ok(mut stream) => {
                let info = stream.info().await.with_context(|| {
                    format!("failed reading JetStream stream {}", config.stream_name)
                })?;
                return reconcile_existing_stream(config, js, &info.config, info.state.bytes).await;
            }
            Err(err) if stream_not_found(&err) => {
                let desired = desired_stream_config(config);
                ensure_bounded_age(&desired)?;
                match js.create_stream(desired).await {
                    Ok(_) => {
                        info!(
                            "created JetStream stream {} owner={} max_bytes={} replicas={} max_age={}s",
                            config.stream_name,
                            OWNER,
                            config.stream_max_bytes,
                            config.stream_replicas,
                            config.stream_max_age().as_secs()
                        );
                        return Ok(());
                    }
                    Err(err) if stream_name_exists(&err) => continue,
                    Err(err) => {
                        return Err(err).with_context(|| {
                            format!(
                                "failed creating JetStream stream {} for subjects {:?}",
                                config.stream_name,
                                config.stream_subjects_resolved()
                            )
                        });
                    }
                }
            }
            Err(err) => {
                return Err(err).with_context(|| {
                    format!("failed looking up JetStream stream {}", config.stream_name)
                });
            }
        }
    }

    anyhow::bail!(
        "JetStream stream {} was neither found nor creatable",
        config.stream_name
    )
}

async fn reconcile_existing_stream(
    config: &Config,
    js: &jetstream::Context,
    existing: &jetstream::stream::Config,
    stored_bytes: u64,
) -> Result<()> {
    let Some(plan) = plan_stream_reconcile(existing, config) else {
        debug!(
            "JetStream stream {} already claimed and reconciled ({})",
            config.stream_name,
            StreamShape::of(existing)
        );
        return Ok(());
    };
    ensure_bounded_age(&plan.config)?;

    if u64::try_from(plan.after.max_bytes).is_ok_and(|cap| stored_bytes > cap) {
        if plan.after.discard == DiscardPolicy::New {
            anyhow::bail!(
                "configured BMP stream cap is below retained usage; increase the cap or explicitly remove retained records before reconciliation"
            );
        }
        warn!(
            "JetStream stream {} stores {} bytes, above the configured max_bytes {}; \
             review retention and stored data before lowering the limit",
            config.stream_name, stored_bytes, plan.after.max_bytes
        );
    }
    info!(
        "reconciling JetStream stream {} stored_bytes={} before: {} after: {}",
        config.stream_name, stored_bytes, plan.before, plan.after
    );

    match js.update_stream(plan.config).await {
        Ok(_) => info!(
            "reconciled JetStream stream {} to {}",
            config.stream_name, plan.after
        ),
        Err(err) if nats_stream::update_refused(&err) => {
            nats_stream::require_stream_covers(
                js,
                &config.stream_name,
                &config.stream_subjects_resolved(),
            )
            .await
            .map_err(anyhow::Error::from_boxed)?;
            warn!(
                "JetStream stream {} configuration is managed elsewhere (update: {err}); using it as it is",
                config.stream_name
            );
        }
        Err(err) => {
            return Err(err).with_context(|| {
                format!("failed updating JetStream stream {}", config.stream_name)
            });
        }
    }
    Ok(())
}

fn stream_not_found(err: &GetStreamError) -> bool {
    matches!(
        err.kind(),
        GetStreamErrorKind::JetStream(js_err) if js_err.error_code() == ErrorCode::STREAM_NOT_FOUND
    )
}

fn stream_name_exists(err: &CreateStreamError) -> bool {
    matches!(
        err.kind(),
        CreateStreamErrorKind::JetStream(js_err) if js_err.error_code() == ErrorCode::STREAM_NAME_EXIST
    )
}

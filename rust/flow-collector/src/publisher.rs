use crate::config::{Config, SecurityConfig, SecurityMode};
use crate::metrics::HostSliceMetricsRegistry;
use anyhow::{Context, Result};
use async_nats::jetstream::{
    self,
    stream::{DiscardPolicy, RetentionPolicy, StorageType},
};
use async_nats::{Client, ConnectOptions};
use jetstream_push::{
    PeerAuthorizer, PushClient, PushClientOptions, PushError, PushErrorKind,
    worker::parse_endpoint_specs,
};
use log::{error, info, warn};
use serviceradar_cert_policy::nats::PeerGuard;
use serviceradar_cert_policy::nats_stream;
use std::cmp::min;
use std::collections::VecDeque;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use tokio::sync::mpsc::error::TryRecvError;
use tokio::time::sleep;

#[path = "publisher_batch.rs"]
mod batch;
pub use batch::FLOW_BATCH_CONTENT_TYPE;
use batch::{
    GroupEvent, NEVER_ATTEMPTED_QUEUE_TTL_SECS, PUBLISH_CONCURRENCY, PendingPublish,
    PublishScratch, horizon_reason, past_retry_horizon, submit_and_drain_group,
};

struct CertPolicyPeer(PeerGuard);

impl PeerAuthorizer for CertPolicyPeer {
    fn ensure_authorized(&self) -> std::result::Result<(), String> {
        self.0.ensure_authorized().map_err(|e| e.to_string())
    }

    fn on_disconnect(&self) {
        self.0.clear_peer();
    }

    fn refresh_policy(&self) {
        self.0.refresh_policy();
    }
}

fn resolved_nats_tls_paths(
    security: Option<&SecurityConfig>,
) -> (Option<PathBuf>, Option<PathBuf>, Option<PathBuf>) {
    let Some(sec) = security.filter(|sec| matches!(sec.mode, SecurityMode::Mtls)) else {
        return (None, None, None);
    };
    (
        sec.ca_file_path(),
        sec.cert_file_path(),
        sec.key_file_path(),
    )
}

/// Preferred JetStream de-duplication window for the dedicated flows stream.
/// Capped by max_age and the common NATS server limit (jetstream.limits.duplicate_window,
/// default 2m). Raising above the server limit fails stream create with 10052.
pub(crate) const PREFERRED_DUPLICATE_WINDOW_SECS: u64 = 120;
/// Operational upper bound on post-attempt retry age. Always also capped by the
/// verified stream duplicate_window. Prevents multi-hour HOL blocking when an
/// existing stream preserves a large window.
const MAX_OPERATIONAL_RETRY_AGE_SECS: u64 = 90;
/// Subject retained on a detached stream when NATS refuses an empty subject list.
/// This is stream plumbing, never durable flow ownership.
const DETACHED_SENTINEL_SUBJECT: &str = "_empty.detached";

/// Maximum encoded `FlowBatch` payload size (512 KiB) so batches stay well
/// under NATS default `max_payload` (1 MiB) and consumer `pull_max_bytes`.
const MAX_FLOW_BATCH_BYTES: usize = 512 * 1024;
/// Maximum hold time for a partial `FlowBatch` before flushing to JetStream.
const FLOW_BATCH_FLUSH_INTERVAL: Duration = Duration::from_millis(50);

/// Flow publish channel item: subject, payload, and **ingress** time (UDP accept).
/// Ingress Instant is set at the listener so never-attempted TTL bounds total hold
/// across per-listener + shared queues, not only time spent in the publisher.
pub type OutboundFlow = (Arc<str>, Vec<u8>, Instant);

#[inline]
fn is_batchable_flow_subject(subject: &str) -> bool {
    subject.starts_with("flows.raw.")
}

#[inline]
fn encode_varint_u64(mut value: u64, dst: &mut bytes::BytesMut) {
    use bytes::BufMut;
    loop {
        let byte = (value as u8) & 0x7f;
        value >>= 7;
        if value == 0 {
            dst.put_u8(byte);
            break;
        }
        dst.put_u8(byte | 0x80);
    }
}

#[inline]
fn varint_len_u64(mut value: u64) -> usize {
    let mut len = 1;
    while value >= 0x80 {
        value >>= 7;
        len += 1;
    }
    len
}

#[inline]
fn append_flow_frame(dst: &mut bytes::BytesMut, payload: &[u8]) {
    use bytes::BufMut;
    dst.put_u8(0x0a);
    encode_varint_u64(payload.len() as u64, dst);
    dst.extend_from_slice(payload);
}

struct PendingBatch {
    buf: bytes::BytesMut,
    flow_count: usize,
    earliest_ingress_at: Instant,
    deadline: Instant,
}

impl PendingBatch {
    fn new(now: Instant) -> Self {
        Self {
            buf: bytes::BytesMut::with_capacity(4096),
            flow_count: 0,
            earliest_ingress_at: now,
            deadline: now + FLOW_BATCH_FLUSH_INTERVAL,
        }
    }

    fn push_frame(&mut self, payload: &[u8], ingress_at: Instant) {
        if self.flow_count == 0 {
            self.earliest_ingress_at = ingress_at;
            self.deadline = Instant::now() + FLOW_BATCH_FLUSH_INTERVAL;
        } else if ingress_at < self.earliest_ingress_at {
            self.earliest_ingress_at = ingress_at;
        }
        append_flow_frame(&mut self.buf, payload);
        self.flow_count += 1;
    }

    fn into_pending_publish(self, subject: Arc<str>) -> PendingPublish {
        let msg_id = next_batch_msg_id(&subject, &self.buf);
        PendingPublish {
            subject,
            payload: self.buf.freeze(),
            msg_id,
            flow_count: self.flow_count,
            content_type: Some(FLOW_BATCH_CONTENT_TYPE),
            ingress_at: self.earliest_ingress_at,
            first_attempt_at: None,
            ever_ambiguous: false,
        }
    }
}

#[derive(Default)]
struct FlowBatcher {
    by_subject: std::collections::HashMap<Arc<str>, PendingBatch>,
}

impl FlowBatcher {
    fn push(&mut self, outbound: OutboundFlow, max_flows: usize, out: &mut Vec<PendingPublish>) {
        let (subject, payload, ingress_at) = outbound;
        let max_flows = max_flows.max(1);
        let frame_len = 1 + varint_len_u64(payload.len() as u64) + payload.len();
        if !is_batchable_flow_subject(&subject)
            || max_flows <= 1
            || frame_len > MAX_FLOW_BATCH_BYTES
        {
            out.push(PendingPublish::from_outbound((
                subject, payload, ingress_at,
            )));
            return;
        }

        let needs_flush = self
            .by_subject
            .get(&subject)
            .is_some_and(|b| b.flow_count > 0 && b.buf.len() + frame_len > MAX_FLOW_BATCH_BYTES);
        if needs_flush && let Some(sealed) = self.by_subject.remove(&subject) {
            out.push(sealed.into_pending_publish(Arc::clone(&subject)));
        }

        let entry = self
            .by_subject
            .entry(Arc::clone(&subject))
            .or_insert_with(|| PendingBatch::new(Instant::now()));
        entry.push_frame(&payload, ingress_at);
        if entry.flow_count >= max_flows
            && let Some(sealed) = self.by_subject.remove(&subject)
        {
            out.push(sealed.into_pending_publish(subject));
        }
    }

    fn flush_due(&mut self, now: Instant, out: &mut Vec<PendingPublish>) {
        let due_subjects: Vec<Arc<str>> = self
            .by_subject
            .iter()
            .filter(|(_, b)| now >= b.deadline)
            .map(|(s, _)| Arc::clone(s))
            .collect();
        for subject in due_subjects {
            if let Some(sealed) = self.by_subject.remove(&subject) {
                out.push(sealed.into_pending_publish(subject));
            }
        }
    }

    fn flush_all(&mut self, out: &mut Vec<PendingPublish>) {
        for (subject, sealed) in self.by_subject.drain() {
            if sealed.flow_count > 0 {
                out.push(sealed.into_pending_publish(subject));
            }
        }
    }

    fn next_deadline(&self) -> Option<Instant> {
        self.by_subject.values().map(|b| b.deadline).min()
    }
}

/// NATS requires 0 < duplicate_window <= max_age when max_age is finite.
fn clamp_duplicate_window(desired: Duration, max_age: Duration) -> Duration {
    if max_age.is_zero() {
        // Unlimited retention — desired window is fine.
        desired
    } else if desired > max_age {
        max_age
    } else if desired.is_zero() {
        // Never set a zero window when we intend de-dup; use min(max_age, desired)
        // but desired is non-zero from DUPLICATE_WINDOW_SECS.
        max_age.min(Duration::from_secs(1))
    } else {
        desired
    }
}

pub struct Publisher {
    cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
    push: Option<PushClient>,
    scratch: PublishScratch,
    config: Arc<Config>,
    rx: mpsc::Receiver<OutboundFlow>,
    host_slice_metrics: Arc<HostSliceMetricsRegistry>,
    /// Subjects removed from `events` but not yet confirmed on the target stream.
    /// Preserved across connect retries so a failed restore cannot orphan extension subjects.
    pending_rehome: Vec<String>,
    /// Optional shutdown signal used to cancel initial NATS connection retries promptly.
    shutdown_rx: Option<tokio::sync::watch::Receiver<bool>>,
}

/// Outcome of one publish pass over a pending queue.
#[derive(Debug)]
enum PublishPassResult {
    /// Finished a chunk. `succeeded` = ACKed; `retryable` = requeued failures.
    Completed { succeeded: usize, retryable: usize },
    /// A forced reconnect completed. The caller must re-verify stream ownership
    /// before reasserting readiness or retrying on the new generation.
    Reconnected { succeeded: usize, retryable: usize },
    /// Ambiguous publishes whose connection-generation barrier did not complete.
    /// These items must never enter the ordinary retry queue until the generation changes.
    Quarantined(PublishQuarantine),
    /// Owned stream missing/unusable — readiness must clear and ensure re-run.
    StreamMissing,
    /// Client not Connected — caller must clear readiness.
    Disconnected,
}

impl Publisher {
    pub fn new(
        config: Arc<Config>,
        rx: mpsc::Receiver<OutboundFlow>,
        host_slice_metrics: Arc<HostSliceMetricsRegistry>,
    ) -> Self {
        Self {
            config,
            rx,
            host_slice_metrics,
            pending_rehome: Vec::new(),
            cert_policy: None,
            push: None,
            scratch: PublishScratch::new(),
            shutdown_rx: None,
        }
    }

    pub fn with_shutdown(mut self, shutdown_rx: tokio::sync::watch::Receiver<bool>) -> Self {
        self.shutdown_rx = Some(shutdown_rx);
        self
    }

    fn is_transport_connected(&self, client: &Client) -> bool {
        let control_ok = self
            .cert_policy
            .as_ref()
            .is_none_or(|guard| guard.ensure_authorized().is_ok())
            && matches!(
                client.connection_state(),
                async_nats::connection::State::Connected
            );
        let push_ok = self.push.as_ref().is_some_and(PushClient::is_connected);
        control_ok && push_ok
    }

    async fn wait_until_connected(&self, client: &Client) {
        if self.is_transport_connected(client) {
            return;
        }
        for _ in 0..100 {
            if self.is_transport_connected(client) {
                return;
            }
            sleep(Duration::from_millis(100)).await;
        }
        warn!(
            "NATS transports still not ready after wait (control={}, push_connected={})",
            client.connection_state(),
            self.push.as_ref().is_some_and(PushClient::is_connected)
        );
    }

    pub async fn run(mut self) -> Result<()> {
        // Never inherit a previous pod/process readiness or half-written marker.
        clear_publisher_ready(&self.config, "publisher starting")?;
        // verified_dup_window comes from stream ensure INFO — never invent a fallback
        // that could exceed the real window (unsafe for retry age).
        // admin_js: control-plane (INFO/CREATE/UPDATE) with default API timeout.
        // data path uses `self.push` (`jetstream-push` on a dedicated `LocalSet` I/O thread).
        let Some((client, admin_js, _publish_js, verified_dup_window)) =
            self.connect_with_retry().await?
        else {
            info!("Publisher shutdown requested before NATS connection completed");
            return Ok(());
        };
        let mut max_retry_age = max_retry_age_from_window(verified_dup_window);
        mark_publisher_ready(&self.config)?;
        let mut publisher_ready = true;

        let max_retry_queue = self
            .config
            .channel_size
            .max(self.config.batch_size.saturating_mul(4));
        let mut retry_q: VecDeque<PendingPublish> = VecDeque::new();
        let mut batcher = FlowBatcher::default();
        let mut quarantine: Option<PublishQuarantine> = None;
        let mut input_closed = false;
        // Independent of fresh-traffic success — only no-progress retry passes
        // advance exponential backoff.
        let mut next_retry_at = Instant::now();
        let mut retry_backoff = Duration::from_millis(100);
        let max_backoff = Duration::from_secs(5);
        info!(
            "Publisher started (dup_window={:?}, max_retry_age={:?}, never_attempted_ttl={:?}, concurrency={}, flow_batch_size={}, flow_batch_flush_ms={})",
            verified_dup_window,
            max_retry_age,
            Duration::from_secs(NEVER_ATTEMPTED_QUEUE_TTL_SECS),
            PUBLISH_CONCURRENCY,
            self.config.batch_size.max(1),
            FLOW_BATCH_FLUSH_INTERVAL.as_millis()
        );

        loop {
            if let Some(held) = quarantine.as_mut() {
                expire_old_retries(&mut held.items, max_retry_age);
            }

            if let Some(held) = quarantine.as_mut() {
                let mut sealed = Vec::new();
                batcher.flush_all(&mut sealed);
                append_retry_bounded(&mut retry_q, sealed, max_retry_queue);

                if held.observes_new_generation(self.push.as_ref()) {
                    publisher_ready = self
                        .recover_owned_stream(
                            &client,
                            &admin_js,
                            &mut max_retry_age,
                            "ambiguous publish generation changed",
                        )
                        .await?;
                    let released = quarantine.take().expect("quarantine present");
                    append_retry_bounded(&mut retry_q, released.items, max_retry_queue);
                    next_retry_at = Instant::now();
                    retry_backoff = Duration::from_millis(100);
                    continue;
                }

                if publisher_ready {
                    clear_publisher_ready(
                        &self.config,
                        "ambiguous publish awaiting a new NATS generation",
                    )?;
                    publisher_ready = false;
                }
                expire_old_retries(&mut retry_q, max_retry_age);

                // Continue accepting already-arrived channel work, but do not publish
                // anything until the quarantined generation changes. On shutdown,
                // keep waiting safely; main's absolute drain deadline bounds this loop.
                if input_closed {
                    sleep(Duration::from_millis(100)).await;
                } else {
                    tokio::select! {
                        msg = self.rx.recv() => {
                            match msg {
                                Some(m) => {
                                    let mut fresh = Vec::new();
                                    batcher.push(m, self.config.batch_size, &mut fresh);
                                    let (more, closed) = self.drain_fresh_batch(&mut batcher);
                                    fresh.extend(more);
                                    batcher.flush_all(&mut fresh);
                                    input_closed |= closed;
                                    append_retry_bounded(
                                        &mut retry_q,
                                        fresh,
                                        max_retry_queue,
                                    );
                                }
                                None => input_closed = true,
                            }
                        }
                        _ = sleep(Duration::from_millis(100)) => {}
                    }
                }
                continue;
            }

            // Clear readiness while either control or push transport is disconnected
            // or unauthorized so kube endpoints stop sending UDP to a collector that
            // cannot publish; re-ensure after reconnect.
            let connected = self.is_transport_connected(&client);
            if !connected {
                let mut sealed = Vec::new();
                batcher.flush_all(&mut sealed);
                append_retry_bounded(&mut retry_q, sealed, max_retry_queue);
                if publisher_ready {
                    warn!("NATS disconnected; clearing readiness marker");
                    clear_publisher_ready(&self.config, "NATS disconnected")?;
                    publisher_ready = false;
                }
            } else if !publisher_ready {
                publisher_ready = self
                    .recover_owned_stream(&client, &admin_js, &mut max_retry_age, "reconnect")
                    .await?;
            }

            expire_old_retries(&mut retry_q, max_retry_age);

            // Interleave: non-blocking drain of fresh traffic first so retries
            // never head-of-line block the listener channels for the full window.
            let (mut batch, closed) = self.drain_fresh_batch(&mut batcher);
            if batch.is_empty() && !closed {
                let now = Instant::now();
                let wait_retry = !retry_q.is_empty();
                let retry_wait = next_retry_at.saturating_duration_since(now);
                // Cap wait so idle disconnect still clears readiness promptly.
                let readiness_wake = Duration::from_secs(1);
                let mut wait = if wait_retry {
                    retry_wait.min(readiness_wake)
                } else {
                    readiness_wake
                };
                if let Some(deadline) = batcher.next_deadline() {
                    wait = wait.min(deadline.saturating_duration_since(now));
                }
                tokio::select! {
                    msg = self.rx.recv() => {
                        match msg {
                            Some(m) => {
                                batcher.push(m, self.config.batch_size, &mut batch);
                                let (more, more_closed) = self.drain_fresh_batch(&mut batcher);
                                batch.extend(more);
                                if more_closed {
                                    batcher.flush_all(&mut batch);
                                    self.handle_publish_pass(
                                        &client,
                                        &admin_js,
                                        &mut batch,
                                        &mut retry_q,
                                        max_retry_queue,
                                        &mut max_retry_age,
                                        &mut publisher_ready,
                                        &mut quarantine,
                                        &mut next_retry_at,
                                        &mut retry_backoff,
                                        max_backoff,
                                        true,
                                    )
                                    .await?;
                                    return self
                                        .drain_retries_until_empty(
                                            &client,
                                            &admin_js,
                                            &mut retry_q,
                                            &mut max_retry_age,
                                            &mut publisher_ready,
                                            &mut quarantine,
                                        )
                                        .await;
                                }
                            }
                            None => {
                                batcher.flush_all(&mut batch);
                                append_retry_bounded(&mut retry_q, batch, max_retry_queue);
                                return self
                                    .drain_retries_until_empty(
                                        &client,
                                        &admin_js,
                                        &mut retry_q,
                                        &mut max_retry_age,
                                        &mut publisher_ready,
                                        &mut quarantine,
                                    )
                                    .await;
                            }
                        }
                    }
                    _ = sleep(wait) => {
                        // Periodic wake: flush due partial batches / recheck connection & retry schedule.
                        batcher.flush_due(Instant::now(), &mut batch);
                    }
                }
            }

            if closed {
                batcher.flush_all(&mut batch);
            }

            let mut fresh_blocked = false;
            if !batch.is_empty() {
                fresh_blocked = self
                    .handle_publish_pass(
                        &client,
                        &admin_js,
                        &mut batch,
                        &mut retry_q,
                        max_retry_queue,
                        &mut max_retry_age,
                        &mut publisher_ready,
                        &mut quarantine,
                        &mut next_retry_at,
                        &mut retry_backoff,
                        max_backoff,
                        false, // fresh pass does not drive retry backoff schedule
                    )
                    .await?;
            }

            if !fresh_blocked
                && quarantine.is_none()
                && !retry_q.is_empty()
                && Instant::now() >= next_retry_at
            {
                let _ = self
                    .handle_publish_pass(
                        &client,
                        &admin_js,
                        &mut Vec::new(), // empty fresh; drain retry_q directly
                        &mut retry_q,
                        max_retry_queue,
                        &mut max_retry_age,
                        &mut publisher_ready,
                        &mut quarantine,
                        &mut next_retry_at,
                        &mut retry_backoff,
                        max_backoff,
                        true,
                    )
                    .await?;
            }

            if closed {
                return self
                    .drain_retries_until_empty(
                        &client,
                        &admin_js,
                        &mut retry_q,
                        &mut max_retry_age,
                        &mut publisher_ready,
                        &mut quarantine,
                    )
                    .await;
            }
        }
    }

    /// Connect, ensure the owned stream (including any pending cutover), then
    /// return. Used by the Helm bootstrap Job so collector pods never have to
    /// own the durable cutover markers.
    ///
    /// This deliberately reuses `connect_with_retry`, which performs the same
    /// rehome/ownership recovery `run()` does. A second implementation of that
    /// state machine would have to be kept in behavioural parity by hand.
    pub async fn bootstrap_stream(config: Arc<Config>) -> Result<()> {
        // The Job has no listeners, so nothing will ever send on this channel.
        let (_tx, rx) = mpsc::channel(1);
        let mut publisher =
            Publisher::new(config, rx, Arc::new(HostSliceMetricsRegistry::new(vec![])));
        let Some((_client, _admin_js, _publish_js, window)) =
            publisher.connect_with_retry().await?
        else {
            anyhow::bail!("bootstrap_stream shutdown requested before NATS connection completed");
        };
        info!(
            "Bootstrap complete: stream '{}' ensured (dup_window={:?})",
            publisher.config.stream_name, window
        );
        Ok(())
    }

    /// Process either a fresh batch or one retry chunk. A `true` result blocks
    /// a follow-up pass in this iteration, even if stream recovery succeeded.
    #[allow(clippy::too_many_arguments)]
    async fn handle_publish_pass(
        &mut self,
        client: &Client,
        admin_js: &jetstream::Context,
        batch: &mut Vec<PendingPublish>,
        retry_q: &mut VecDeque<PendingPublish>,
        max_retry_queue: usize,
        max_retry_age: &mut Duration,
        publisher_ready: &mut bool,
        quarantine: &mut Option<PublishQuarantine>,
        next_retry_at: &mut Instant,
        retry_backoff: &mut Duration,
        max_backoff: Duration,
        drive_retry_schedule: bool,
    ) -> Result<bool> {
        if quarantine.is_some() {
            append_retry_bounded(retry_q, std::mem::take(batch), max_retry_queue);
            return Ok(true);
        }

        // Merge fresh batch into a local pending for one pass, or process retry_q.
        let result = if !batch.is_empty() {
            self.publish_and_requeue(client, batch, retry_q, max_retry_queue, *max_retry_age)
                .await?
        } else {
            self.wait_until_connected(client).await;
            self.publish_pending(client, retry_q, *max_retry_age)
                .await?
        };

        let blocked = match result {
            PublishPassResult::StreamMissing => {
                *publisher_ready = self
                    .recover_owned_stream(client, admin_js, max_retry_age, "stream missing")
                    .await?;
                if drive_retry_schedule {
                    *next_retry_at = Instant::now() + *retry_backoff;
                }
                true
            }
            PublishPassResult::Disconnected => {
                if *publisher_ready {
                    clear_publisher_ready(&self.config, "NATS disconnected")?;
                    *publisher_ready = false;
                }
                if drive_retry_schedule {
                    *retry_backoff = min(retry_backoff.saturating_mul(2), max_backoff);
                    *next_retry_at = Instant::now() + *retry_backoff;
                }
                true
            }
            PublishPassResult::Quarantined(held) => {
                if *publisher_ready {
                    // publish_pending cleared the marker before forcing reconnect;
                    // keep the in-memory readiness state consistent.
                    *publisher_ready = false;
                }
                merge_quarantine(quarantine, held);
                if drive_retry_schedule {
                    *retry_backoff = min(retry_backoff.saturating_mul(2), max_backoff);
                    *next_retry_at = Instant::now() + *retry_backoff;
                }
                true
            }
            PublishPassResult::Reconnected {
                succeeded,
                retryable,
            } => {
                *publisher_ready = self
                    .recover_owned_stream(
                        client,
                        admin_js,
                        max_retry_age,
                        "forced reconnect after ambiguous publish",
                    )
                    .await?;
                if drive_retry_schedule {
                    update_retry_schedule(
                        retry_q,
                        succeeded,
                        retryable,
                        next_retry_at,
                        retry_backoff,
                        max_backoff,
                    );
                }
                !*publisher_ready
            }
            PublishPassResult::Completed {
                succeeded,
                retryable,
            } => {
                if drive_retry_schedule {
                    update_retry_schedule(
                        retry_q,
                        succeeded,
                        retryable,
                        next_retry_at,
                        retry_backoff,
                        max_backoff,
                    );
                }
                !*publisher_ready
            }
        };
        Ok(blocked)
    }

    fn drain_fresh_batch(&mut self, batcher: &mut FlowBatcher) -> (Vec<PendingPublish>, bool) {
        let max_ready = self.config.batch_size.max(1);
        let max_drained = max_ready.saturating_mul(PUBLISH_CONCURRENCY);
        let mut ready = Vec::new();
        let mut drained = 0usize;
        let mut closed = false;
        while ready.len() < max_ready && drained < max_drained {
            match self.rx.try_recv() {
                Ok(msg) => {
                    drained += 1;
                    batcher.push(msg, max_ready, &mut ready);
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    closed = true;
                    break;
                }
            }
        }
        batcher.flush_due(Instant::now(), &mut ready);
        (ready, closed)
    }

    async fn publish_and_requeue(
        &mut self,
        client: &Client,
        batch: &mut Vec<PendingPublish>,
        retry_q: &mut VecDeque<PendingPublish>,
        max_retry_queue: usize,
        max_retry_age: Duration,
    ) -> Result<PublishPassResult> {
        if batch.is_empty() {
            return Ok(PublishPassResult::Completed {
                succeeded: 0,
                retryable: 0,
            });
        }
        let mut pending: VecDeque<PendingPublish> = std::mem::take(batch).into();
        self.wait_until_connected(client).await;
        let result = self
            .publish_pending(client, &mut pending, max_retry_age)
            .await?;
        append_retry_bounded(retry_q, pending, max_retry_queue);
        Ok(result)
    }

    #[allow(clippy::too_many_arguments)]
    async fn drain_retries_until_empty(
        &mut self,
        client: &Client,
        admin_js: &jetstream::Context,
        retry_q: &mut VecDeque<PendingPublish>,
        max_retry_age: &mut Duration,
        publisher_ready: &mut bool,
        quarantine: &mut Option<PublishQuarantine>,
    ) -> Result<()> {
        let mut backoff = Duration::from_millis(100);
        let max_backoff = Duration::from_secs(5);
        let mut attempts = 0u32;
        while !retry_q.is_empty() || quarantine.is_some() {
            if let Some(held) = quarantine.as_mut() {
                expire_old_retries(&mut held.items, *max_retry_age);
                if held.items.is_empty() {
                    *quarantine = None;
                    continue;
                }
                if held.observes_new_generation(self.push.as_ref()) {
                    *publisher_ready = self
                        .recover_owned_stream(
                            client,
                            admin_js,
                            max_retry_age,
                            "shutdown quarantine generation changed",
                        )
                        .await?;
                    let released = quarantine.take().expect("quarantine present");
                    retry_q.extend(released.items);
                    backoff = Duration::from_millis(100);
                    continue;
                }
                if *publisher_ready {
                    clear_publisher_ready(
                        &self.config,
                        "ambiguous publish awaiting a new NATS generation",
                    )?;
                    *publisher_ready = false;
                }
                attempts += 1;
                if attempts >= 500 {
                    return Err(anyhow::anyhow!(
                        "publisher shutting down with {} quarantined flow message(s) awaiting a new NATS generation",
                        held.items.len()
                    ));
                }
                sleep(backoff).await;
                backoff = min(backoff.saturating_mul(2), max_backoff);
                continue;
            }

            expire_old_retries(retry_q, *max_retry_age);
            if retry_q.is_empty() {
                break;
            }
            attempts += 1;
            self.wait_until_connected(client).await;
            match self
                .publish_pending(client, retry_q, *max_retry_age)
                .await?
            {
                PublishPassResult::StreamMissing => {
                    *publisher_ready = self
                        .recover_owned_stream(client, admin_js, max_retry_age, "shutdown drain")
                        .await?;
                    // Progress may resume after re-ensure — do not sleep yet.
                    continue;
                }
                PublishPassResult::Disconnected => {
                    if *publisher_ready {
                        clear_publisher_ready(&self.config, "NATS disconnected")?;
                        *publisher_ready = false;
                    }
                    sleep(backoff).await;
                    backoff = min(backoff.saturating_mul(2), max_backoff);
                }
                PublishPassResult::Quarantined(held) => {
                    *publisher_ready = false;
                    merge_quarantine(quarantine, held);
                }
                PublishPassResult::Reconnected {
                    succeeded,
                    retryable,
                } => {
                    *publisher_ready = self
                        .recover_owned_stream(
                            client,
                            admin_js,
                            max_retry_age,
                            "shutdown forced reconnect",
                        )
                        .await?;
                    if retry_q.is_empty() {
                        break;
                    }
                    if succeeded > 0 {
                        backoff = Duration::from_millis(100);
                        continue;
                    }
                    if retryable > 0 {
                        sleep(backoff).await;
                        backoff = min(backoff.saturating_mul(2), max_backoff);
                    }
                }
                PublishPassResult::Completed {
                    succeeded,
                    retryable,
                } => {
                    if retry_q.is_empty() {
                        break;
                    }
                    // Immediate next chunk after successful ACKs; back off only
                    // when the pass made no progress.
                    if succeeded > 0 {
                        backoff = Duration::from_millis(100);
                        continue;
                    }
                    if retryable > 0 {
                        sleep(backoff).await;
                        backoff = min(backoff.saturating_mul(2), max_backoff);
                    }
                }
            }
            if attempts >= 500 {
                return Err(anyhow::anyhow!(
                    "publisher shutting down with {} unacked flow message(s)",
                    retry_q.len()
                ));
            }
        }
        info!("Publisher channel closed, shutting down");
        Ok(())
    }

    /// Clear readiness, re-verify owned stream ownership, then re-assert ready
    /// only if both control and push transports remain connected and authorized.
    async fn recover_owned_stream(
        &self,
        client: &Client,
        admin_js: &jetstream::Context,
        max_retry_age: &mut Duration,
        reason: &str,
    ) -> Result<bool> {
        error!("Owned JetStream stream unavailable ({reason}); clearing ready and re-ensuring");
        clear_publisher_ready(&self.config, &format!("owned stream unavailable: {reason}"))?;
        self.wait_until_connected(client).await;
        if !self.is_transport_connected(client) {
            return Ok(false);
        }
        let window = match self.ensure_owned_stream(admin_js).await {
            Ok(window) => window,
            Err(err) => {
                clear_publisher_ready(&self.config, &err.to_string())?;
                return Err(err);
            }
        };
        *max_retry_age = max_retry_age_from_window(window);
        if !self.is_transport_connected(client) {
            clear_publisher_ready(&self.config, "push transport disconnected during recovery")?;
            return Ok(false);
        }
        mark_publisher_ready(&self.config)?;
        info!(
            "Stream re-ensure complete (dup_window={:?}, max_retry_age={:?})",
            window, *max_retry_age
        );
        Ok(true)
    }

    async fn ensure_owned_stream(&self, admin_js: &jetstream::Context) -> Result<Duration> {
        let desired_max_age = Duration::from_secs(self.config.stream_max_age_secs);
        let mut subjects = self.config.stream_subjects_resolved();
        let mut published = subjects.clone();
        // Recover post-cutover ownership (includes migrated extension subjects
        // that are no longer in live config / pending_rehome).
        let ownership_path = ownership_state_path(&self.config);
        if let Some(inv) = load_ownership_inventory(&ownership_path)?
            && inv.stream == self.config.stream_name
        {
            for s in inv.subjects {
                if !subjects.iter().any(|x| x == &s) {
                    subjects.push(s);
                }
            }
        }
        // In-progress rehome marker still applies during cutover recovery.
        let rehome_path = rehome_state_path(&self.config);
        if let Some(marker) = load_rehome_marker(&rehome_path)? {
            for s in marker.subjects {
                published.push(s.clone());
                if !subjects.iter().any(|x| x == &s) {
                    subjects.push(s);
                }
            }
        }
        subjects = normalize_stream_subjects(subjects);

        if self.config.stream_name == "events" {
            return ensure_legacy_events_subjects_only(admin_js, &subjects).await;
        }
        let (window, verified_subjects) = ensure_flows_stream(
            admin_js,
            &self.config.stream_name,
            &subjects,
            &published,
            self.config.stream_max_bytes,
            desired_max_age,
            self.config.stream_replicas,
        )
        .await?;
        // Persist verified INFO subjects before any readiness reassert.
        write_ownership_inventory(
            &ownership_path,
            &OwnershipInventory {
                stream: self.config.stream_name.clone(),
                subjects: verified_subjects,
            },
        )?;
        Ok(window)
    }

    async fn publish_pending(
        &mut self,
        client: &Client,
        pending: &mut VecDeque<PendingPublish>,
        max_retry_age: Duration,
    ) -> Result<PublishPassResult> {
        if !self.is_transport_connected(client) {
            warn!(
                "NATS transports not ready; deferring {} publish(es)",
                pending.len()
            );
            return Ok(PublishPassResult::Disconnected);
        }
        let Some(push) = self.push.clone() else {
            return Ok(PublishPassResult::Disconnected);
        };
        let limit = pending.len().min(self.config.batch_size.max(1));
        if limit == 0 {
            return Ok(PublishPassResult::Completed {
                succeeded: 0,
                retryable: 0,
            });
        }

        let mut batch = Vec::with_capacity(limit);
        for _ in 0..limit {
            if let Some(item) = pending.pop_front() {
                batch.push(item);
            }
        }

        let config = Arc::clone(&self.config);
        let ack_timeout = Duration::from_millis(config.publish_timeout_ms.max(1_000));
        let expected_stream = config.stream_name.as_bytes();
        let expected_domain = config.nats_domain.as_deref().map(str::as_bytes);
        let cert_policy = self.cert_policy.clone();
        let host_slice_metrics = Arc::clone(&self.host_slice_metrics);
        let mut failed = VecDeque::new();
        let mut ambiguous = VecDeque::new();
        let mut stream_missing = false;
        let mut succeeded = 0usize;
        let mut batch_iter = batch.into_iter().peekable();

        while batch_iter.peek().is_some() {
            submit_and_drain_group(
                &push,
                expected_stream,
                expected_domain,
                ack_timeout,
                max_retry_age,
                &mut self.scratch,
                || {
                    cert_policy
                        .as_ref()
                        .is_none_or(|guard| guard.ensure_authorized().is_ok())
                        && matches!(
                            client.connection_state(),
                            async_nats::connection::State::Connected
                        )
                        && push.is_connected()
                },
                || batch_iter.next(),
                |event| match event {
                    GroupEvent::Expired(item) => {
                        error!(
                            "Dropping publish for subject {} id={} at send ({})",
                            item.subject,
                            item.msg_id,
                            horizon_reason(&item, max_retry_age)
                        );
                    }
                    GroupEvent::NotReady(item) => {
                        warn!(
                            "NATS disconnected before publish of subject {} id={}; will retry",
                            item.subject, item.msg_id
                        );
                        failed.push_back(item);
                    }
                    GroupEvent::SubmitErr(item, e) => match classify_push_error(&e) {
                        PublishDisposition::StreamMissing => {
                            error!(
                                "NATS stream missing on send for subject {} id={}: {} — preserving",
                                item.subject, item.msg_id, e
                            );
                            stream_missing = true;
                            failed.push_back(item);
                        }
                        PublishDisposition::Permanent => {
                            error!(
                                "Permanent NATS send failure for subject {} id={}: {} — dropping",
                                item.subject, item.msg_id, e
                            );
                        }
                        _ => {
                            error!(
                                "Failed to publish to NATS subject {} id={}: {} — will retry",
                                item.subject, item.msg_id, e
                            );
                            failed.push_back(item);
                        }
                    },
                    GroupEvent::Ack(item, bytes) => {
                        host_slice_metrics.record_publish_count(&item.subject, item.flow_count, bytes);
                        succeeded += 1;
                    }
                    GroupEvent::AckErr(mut item, e, submitted_at) => {
                        if e.was_attempted() {
                            item = item.mark_attempted_at(submitted_at);
                        }
                        let disposition = classify_push_error(&e);
                        match disposition {
                            PublishDisposition::StreamMissing => {
                                error!(
                                    "NATS stream missing for subject {} id={}: {} — preserving and re-ensuring",
                                    item.subject, item.msg_id, e
                                );
                                stream_missing = true;
                                failed.push_back(item.clear_attempt_if_certain());
                            }
                            PublishDisposition::Permanent => {
                                error!(
                                    "Permanent NATS publish failure for subject {} id={}: {} — dropping",
                                    item.subject, item.msg_id, e
                                );
                            }
                            PublishDisposition::Negative | PublishDisposition::Transient => {
                                warn!(
                                    "NATS publish {} for subject {} id={}: {} — will retry",
                                    disposition_label(disposition),
                                    item.subject,
                                    item.msg_id,
                                    e
                                );
                                failed.push_back(item.clear_attempt_if_certain());
                            }
                            PublishDisposition::Ambiguous => {
                                warn!(
                                    "NATS publish ACK ambiguous for subject {} id={}: {} — will force-reconnect then retry",
                                    item.subject, item.msg_id, e
                                );
                                ambiguous.push_back(item.mark_ambiguous_at(submitted_at));
                            }
                        }
                    }
                },
            )
            .await;
            if !ambiguous.is_empty() || stream_missing || !self.is_transport_connected(client) {
                failed.extend(batch_iter);
                break;
            }
        }

        // Wait for a new connection generation before requeueing ambiguous
        // items. force_reconnect alone is not a cancellation barrier — the
        // old connection may still flush queued commands first.
        let mut reconnected = false;
        if !ambiguous.is_empty() {
            warn!(
                "Force-reconnecting jetstream-push after {} ambiguous in-flight publish(es); waiting for generation change",
                ambiguous.len()
            );
            // Fail readiness closed before requesting a reconnect. It may remain
            // on the old socket for a while, so never reassert until a distinct
            // push generation is observed and stream ownership is re-verified.
            clear_publisher_ready(&self.config, "ambiguous in-flight publish")?;
            match force_reconnect_and_await_push_generation(&push, Duration::from_secs(15)).await {
                Ok(()) => {
                    reconnected = true;
                    while let Some(item) = ambiguous.pop_front() {
                        if past_retry_horizon(&item, max_retry_age) {
                            error!(
                                "Dropping ambiguous publish for subject {} id={} after reconnect ({})",
                                item.subject,
                                item.msg_id,
                                horizon_reason(&item, max_retry_age)
                            );
                        } else {
                            failed.push_back(item);
                        }
                    }
                }
                Err(e) => {
                    if !e.can_quarantine() {
                        return Err(anyhow::anyhow!(
                            "cannot establish an ambiguous-publish reconnect barrier: {e}"
                        ));
                    }
                    // Do not enqueue a second attempt on the same connection
                    // generation. Ordinary negative/pre-send failures remain in
                    // `pending`; only ambiguous items enter the generation-keyed
                    // quarantine.
                    error!(
                        "Ambiguous publish generation barrier failed ({e}); quarantining {} item(s)",
                        ambiguous.len()
                    );
                    let held = PublishQuarantine {
                        generation: e.before,
                        saw_not_connected: e.saw_not_connected,
                        items: ambiguous,
                    };
                    failed.append(pending);
                    *pending = failed;
                    return Ok(PublishPassResult::Quarantined(held));
                }
            }
        }

        let retryable = failed.len();
        // Preserve remaining unattempted (if any) then failures.
        failed.append(pending);
        *pending = failed;
        if stream_missing {
            Ok(PublishPassResult::StreamMissing)
        } else if reconnected {
            Ok(PublishPassResult::Reconnected {
                succeeded,
                retryable,
            })
        } else if succeeded == 0 && !self.is_transport_connected(client) {
            Ok(PublishPassResult::Disconnected)
        } else {
            Ok(PublishPassResult::Completed {
                succeeded,
                retryable,
            })
        }
    }

    async fn connect_once(
        &mut self,
    ) -> Result<(Client, jetstream::Context, jetstream::Context, Duration)> {
        let mut options =
            serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(ConnectOptions::new());

        if let Some(sec) = &self.config.security {
            match sec.mode {
                SecurityMode::Mtls => {
                    if let Some(ca_path) = sec.ca_file_path() {
                        options = options.add_root_certificates(ca_path);
                    }
                    if let (Some(cert_path), Some(key_path)) =
                        (sec.cert_file_path(), sec.key_file_path())
                    {
                        options = options.add_client_certificate(cert_path, key_path);
                    }
                }
                SecurityMode::None => {
                    anyhow::ensure!(
                        sec.cert_policy_file.is_none() && sec.cert_policy_local_leaf_file.is_none(),
                        "managed certificate policy requires mTLS mode"
                    );
                }
            }
        }

        if let Some(creds_file) = &self.config.nats_creds_file {
            options = options
                .credentials_file(creds_file)
                .await
                .with_context(|| format!("Failed to load NATS creds file {}", creds_file))?;
        }

        let security = self.config.security.as_ref();
        let policy_file = security
            .and_then(|sec| sec.cert_policy_file.as_deref())
            .map(std::path::Path::new);
        let (ca, cert, key) = resolved_nats_tls_paths(security);
        let (client, guard) = serviceradar_cert_policy::nats::connect(
            options,
            &self.config.nats_url,
            policy_file,
            security
                .and_then(|sec| sec.cert_policy_local_leaf_file.as_deref())
                .map(std::path::Path::new),
            ca.as_deref(),
            cert.as_deref(),
            key.as_deref(),
        )
        .await
        .map_err(anyhow::Error::from_boxed)?;
        self.cert_policy = guard.map(Arc::new);
        let (managed_tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) =
            if let Some(guard) = self.cert_policy.as_deref() {
                let ca_path = ca
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("managed NATS TLS requires a CA file"))?;
                let cert_path = cert.as_deref().ok_or_else(|| {
                    anyhow::anyhow!("managed NATS TLS requires a client certificate")
                })?;
                let key_path = key
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("managed NATS TLS requires a private key"))?;
                let (tls, peer_guard) = guard
                    .peer_tls(&self.config.nats_url, ca_path, cert_path, key_path)
                    .map_err(anyhow::Error::from_boxed)?;
                (Some(tls), Some(Arc::new(CertPolicyPeer(peer_guard))))
            } else {
                (None, None)
            };
        let ack_timeout = Duration::from_millis(self.config.publish_timeout_ms.max(1_000));
        let endpoints = parse_endpoint_specs(
            &self.config.nats_url,
            self.config.nats_creds_file.as_deref().map(Path::new),
            false,
            false,
            ca.as_deref(),
            cert.as_deref(),
            key.as_deref(),
            managed_tls,
        )?;
        let push_opts = PushClientOptions::new("flow-js-push", endpoints, ack_timeout)
            .with_authorizer(authorizer);
        let push_client = PushClient::connect(push_opts).await?;
        self.push = Some(push_client);
        // Control-plane context keeps the library default API timeout so a low
        // publish_timeout_ms cannot spuriously fail stream INFO/CREATE/UPDATE.
        let admin_js = match &self.config.nats_domain {
            Some(domain) => jetstream::with_domain(client.clone(), domain),
            None => jetstream::new(client.clone()),
        };
        // Data-path uses `self.push` (`jetstream-push` on a dedicated `LocalSet` I/O thread).
        let publish_js = admin_js.clone();

        let required_subjects = self.config.stream_subjects_resolved();
        let desired_max_age = Duration::from_secs(self.config.stream_max_age_secs);
        let rehome_path = rehome_state_path(&self.config);

        // Recover durable rehome marker — always load its subjects, even on target mismatch
        // (e.g. crash after detach then Helm rollback to stream_name=events).
        // Retain the target: on rollback it may be the only durable evidence of
        // which newly-created stream must be detached after a late forward crash.
        let rehome_marker = load_rehome_marker(&rehome_path)?;
        self.pending_rehome = rehome_marker
            .as_ref()
            .map(|marker| marker.subjects.clone())
            .unwrap_or_default();
        if let Some(marker) = rehome_marker.as_ref() {
            info!(
                "Loaded {} subject(s) from durable rehome marker at {} (marker_target={}, config_stream={})",
                self.pending_rehome.len(),
                rehome_path.display(),
                marker.target_stream,
                self.config.stream_name
            );

            if marker.target_stream != self.config.stream_name {
                warn!(
                    "Rehome marker target '{}' differs from configured stream '{}'; transferring recorded subjects",
                    marker.target_stream, self.config.stream_name
                );
            }
        }

        if self.config.stream_name == "events" {
            // Legacy / rollback: after a completed cutover the rehome marker is
            // gone but ownership inventory still records subjects on `flows`.
            // Reverse-transfer those filters before attaching to events or
            // JetStream returns cross-stream subject-overlap (10065).
            warn!(
                "flow-collector stream_name is 'events' (legacy). Refusing to apply \
                 stream_max_bytes/max_age to the shared events bus. Migrate config to \
                 stream_name=flows (see docs/docs/netflow.md)."
            );
            let ownership_path = ownership_state_path(&self.config);
            let ownership = load_ownership_inventory(&ownership_path)?;
            let restore = rollback_restore_subjects(
                &required_subjects,
                &self.pending_rehome,
                ownership.as_ref(),
            );
            let detach_sources =
                rollback_detach_sources(rehome_marker.as_ref(), ownership.as_ref());
            if !detach_sources.is_empty() {
                // Preserve a source target until every remote detach completes.
                // If the process crashes mid-detach, the next rollback can still
                // identify at least the marker-named source; ownership inventory
                // retains any additional source.
                let source_target = rehome_marker
                    .as_ref()
                    .filter(|marker| marker.target_stream != "events")
                    .map(|marker| marker.target_stream.clone())
                    .unwrap_or_else(|| detach_sources[0].0.clone());
                write_rehome_marker(
                    &rehome_path,
                    &RehomeMarker {
                        target_stream: source_target,
                        subjects: restore.clone(),
                    },
                )?;

                for (stream, subjects) in &detach_sources {
                    info!(
                        "Rollback: detaching {} subject(s) from '{}' before attaching to events",
                        subjects.len(),
                        stream
                    );
                    detach_subjects_from_stream(&admin_js, stream, subjects).await?;
                }

                // Detaches are complete. Flip the durable target before attaching
                // to events so a crash during the final ensure restores there.
                write_rehome_marker(
                    &rehome_path,
                    &RehomeMarker {
                        target_stream: "events".to_string(),
                        subjects: restore.clone(),
                    },
                )?;
            }
            let dup_window = ensure_legacy_events_subjects_only(&admin_js, &restore).await?;
            // Inventory now reflects events ownership (or clear if empty).
            write_ownership_inventory(
                &ownership_path,
                &OwnershipInventory {
                    stream: "events".to_string(),
                    subjects: restore.clone(),
                },
            )?;
            self.pending_rehome.clear();
            clear_rehome_marker(&rehome_path);
            info!(
                "Connected to NATS at {} (legacy events stream, dup_window={:?})",
                self.config.nats_url, dup_window
            );
            return Ok((client, admin_js, publish_js, dup_window));
        }

        // Dedicated flows stream path
        {
            // Rehome flow subjects off events onto the dedicated stream.
            let held_by_events = match rehome_subjects_from_events(
                &admin_js,
                &required_subjects,
                &self.config.stream_name,
                &rehome_path,
            )
            .await
            {
                Ok((subjects, held)) => {
                    self.pending_rehome
                        .retain(|s| !held.iter().any(|h| nats_filters_intersect(h, s)));
                    for subject in subjects {
                        if !self.pending_rehome.iter().any(|s| s == &subject) {
                            self.pending_rehome.push(subject);
                        }
                    }
                    held
                }
                Err(err) => {
                    warn!(
                        "Could not rehome flow subjects off shared events stream: {}",
                        err
                    );
                    return Err(err);
                }
            };

            let mut target_subjects = required_subjects.clone();
            for subject in &self.pending_rehome {
                if !target_subjects.iter().any(|s| s == subject) {
                    target_subjects.push(subject.clone());
                }
            }
            target_subjects = normalize_stream_subjects(target_subjects);
            let published_subjects = target_subjects.clone();

            // Union durable post-cutover ownership so runtime recovery after
            // stream delete still recreates extension subjects (e.g. ipfix).
            // Two streams cannot own one subject, so leave out what events holds.
            let ownership_path = ownership_state_path(&self.config);
            if let Some(inv) = load_ownership_inventory(&ownership_path)?
                && inv.stream == self.config.stream_name
            {
                for s in inv.subjects {
                    if !held_by_events.iter().any(|h| nats_filters_intersect(h, &s))
                        && !target_subjects.iter().any(|x| x == &s)
                    {
                        target_subjects.push(s);
                    }
                }
                target_subjects = normalize_stream_subjects(target_subjects);
            }

            let dup_window = match ensure_flows_stream(
                &admin_js,
                &self.config.stream_name,
                &target_subjects,
                &published_subjects,
                self.config.stream_max_bytes,
                desired_max_age,
                self.config.stream_replicas,
            )
            .await
            {
                Ok((window, verified_subjects)) => {
                    // Persist verified post-ensure ownership BEFORE clearing the
                    // rehome marker so a crash cannot leave neither durable.
                    write_ownership_inventory(
                        &ownership_path,
                        &OwnershipInventory {
                            stream: self.config.stream_name.clone(),
                            subjects: verified_subjects,
                        },
                    )?;
                    self.pending_rehome.clear();
                    clear_rehome_marker(&rehome_path);
                    window
                }
                Err(err) => {
                    if !self.pending_rehome.is_empty() {
                        match restore_subjects_to_events(&admin_js, &self.pending_rehome).await {
                            Ok(()) => {
                                self.pending_rehome.clear();
                                clear_rehome_marker(&rehome_path);
                            }
                            Err(restore_err) => {
                                error!(
                                    "Failed to restore rehomed subjects after target stream error                                      (marker retained at {}): {restore_err}",
                                    rehome_path.display()
                                );
                                return Err(
                                    err.context(format!("restore also failed: {restore_err}"))
                                );
                            }
                        }
                    }
                    return Err(err);
                }
            };

            info!(
                "Connected to NATS at {} and ensured stream '{}' exists (max_bytes={}, max_age={:?}, replicas={}, dup_window={:?})",
                self.config.nats_url,
                self.config.stream_name,
                self.config.stream_max_bytes,
                desired_max_age,
                self.config.stream_replicas,
                dup_window
            );

            Ok((client, admin_js, publish_js, dup_window))
        }
    }

    async fn connect_with_retry(
        &mut self,
    ) -> Result<Option<(Client, jetstream::Context, jetstream::Context, Duration)>> {
        let mut attempt: u32 = 0;
        let initial_backoff = Duration::from_millis(500);
        let max_backoff = Duration::from_secs(30);
        let mut backoff = min(initial_backoff, max_backoff);
        let max_attempts = 60;

        loop {
            if self.shutdown_rx.as_ref().is_some_and(|rx| *rx.borrow()) {
                return Ok(None);
            }
            attempt += 1;
            let connect_result = if let Some(mut rx) = self.shutdown_rx.clone() {
                tokio::select! {
                    biased;
                    changed = rx.changed() => {
                        if changed.is_err() || *rx.borrow() {
                            return Ok(None);
                        }
                        continue;
                    }
                    res = self.connect_once() => res,
                }
            } else {
                self.connect_once().await
            };
            match connect_result {
                Ok(conn) => return Ok(Some(conn)),
                Err(err) => {
                    clear_publisher_ready(&self.config, &err.to_string())?;
                    if attempt >= max_attempts {
                        error!(
                            "NATS connection attempt {} failed: {}. Giving up after {} attempts.",
                            attempt, err, max_attempts
                        );
                        return Err(err);
                    }

                    warn!(
                        "NATS connection attempt {} failed: {}. Retrying in {:?}...",
                        attempt, err, backoff
                    );
                    if let Some(mut rx) = self.shutdown_rx.clone() {
                        tokio::select! {
                            biased;
                            changed = rx.changed() => {
                                if changed.is_err() || *rx.borrow() {
                                    return Ok(None);
                                }
                            }
                            _ = sleep(backoff) => {}
                        }
                    } else {
                        sleep(backoff).await;
                    }

                    let doubled = backoff.checked_mul(2).unwrap_or(max_backoff);
                    backoff = min(doubled, max_backoff);
                }
            }
        }
    }
}

/// Removes rehomeable flow subjects from `events` and returns the exact set
/// removed so the caller can union them into the target stream (including
/// extension subjects like `flows.raw.ipfix` not listed in this process config).
///
/// Writes a durable rehome marker **before** the events UPDATE so a crash between
/// detach and attach can recover the exact subject set on the next start.
///
/// When the broker refuses the update, the second list names the flow subjects
/// that stay on `events`. They are in neither the first list nor the marker. A
/// subject this collector publishes to must not stay there: that is an error.
async fn rehome_subjects_from_events(
    js: &jetstream::Context,
    required_subjects: &[String],
    target_stream: &str,
    rehome_path: &Path,
) -> Result<(Vec<String>, Vec<String>)> {
    let mut events = match js.get_stream("events").await {
        Ok(stream) => stream,
        Err(err) if is_stream_not_found(&err) => return Ok((Vec::new(), Vec::new())),
        Err(err) => {
            return Err(anyhow::anyhow!(
                "failed to INFO events stream during rehome: {err}"
            ));
        }
    };

    let info = events.info().await?;
    let mut updated = info.config.clone();
    let mut removed = Vec::new();
    updated.subjects.retain(|s| {
        if is_rehomeable_flow_subject(s, required_subjects) {
            removed.push(s.clone());
            false
        } else {
            true
        }
    });

    if removed.is_empty() {
        return Ok((removed, Vec::new()));
    }

    // Persist complete unresolved set (existing marker ∪ removed) before detach.
    let mut subjects = removed.clone();
    if let Ok(Some(existing)) = load_rehome_marker(rehome_path) {
        for s in existing.subjects {
            if !subjects.iter().any(|x| x == &s) {
                subjects.push(s);
            }
        }
    }
    write_rehome_marker(
        rehome_path,
        &RehomeMarker {
            target_stream: target_stream.to_string(),
            subjects: subjects.clone(),
        },
    )?;
    // Return the full set so callers can union into pending_rehome.
    let mut removed = subjects;

    info!(
        "Removing {} flow subject(s) from shared events stream so dedicated stream can own them: {:?}",
        removed.len(),
        removed
    );
    let refused = match js.update_stream(updated).await {
        Ok(_) => return Ok((removed, Vec::new())),
        Err(err) if nats_stream::update_refused(&err) => err,
        Err(err) => return Err(err.into()),
    };

    let current = js.get_stream("events").await.map_err(|err| {
        anyhow::anyhow!(
            "the update of stream 'events' got no answer and the stream cannot be read: {err}"
        )
    })?;
    let held: Vec<String> = current
        .cached_info()
        .config
        .subjects
        .iter()
        .filter(|s| is_rehomeable_flow_subject(s, required_subjects))
        .cloned()
        .collect();
    if held.is_empty() {
        // The update was applied and only its answer was lost.
        return Ok((removed, held));
    }
    // The marker lists only subjects that are off events.
    removed.retain(|s| !held.iter().any(|h| nats_filters_intersect(h, s)));
    if removed.is_empty() {
        clear_rehome_marker(rehome_path);
    } else {
        write_rehome_marker(
            rehome_path,
            &RehomeMarker {
                target_stream: target_stream.to_string(),
                subjects: removed.clone(),
            },
        )?;
    }
    if required_subjects
        .iter()
        .any(|required| held.iter().any(|s| subject_covers(s, required)))
    {
        return Err(anyhow::anyhow!(
            "stream 'events' still holds flow subject(s) {held:?}, so stream '{target_stream}' \
             cannot own every subject this collector publishes to (update: {refused})"
        ));
    }
    warn!(
        "stream 'events' keeps flow subject(s) {held:?} (update: {refused}); \
         this collector does not publish to them and continues"
    );
    Ok((removed, held))
}

/// Legacy stream_name=events: merge required flow subjects only — never rewrite
/// shared retention/discard/storage that would evict logs/OTEL.
async fn ensure_legacy_events_subjects_only(
    js: &jetstream::Context,
    required_subjects: &[String],
) -> Result<Duration> {
    let mut events = match js.get_stream("events").await {
        Ok(stream) => stream,
        Err(err) if is_stream_not_found(&err) => {
            return Err(anyhow::anyhow!(
                "stream_name=events but events stream is missing; create it out-of-band or migrate to stream_name=flows"
            ));
        }
        Err(err) => {
            return Err(anyhow::anyhow!("failed to INFO events stream: {err}"));
        }
    };

    let info = events.info().await?;
    let existing_max_bytes = info.config.max_bytes;
    let existing_max_age = info.config.max_age;
    let mut updated = info.config.clone();
    let mut needs_update = false;
    for required in required_subjects {
        let covered = updated
            .subjects
            .iter()
            .any(|s| s == required || subject_covers(s, required));
        if !covered {
            updated.subjects.push(required.clone());
            needs_update = true;
        }
    }
    let normalized = normalize_stream_subjects(updated.subjects.clone());
    if normalized != updated.subjects {
        updated.subjects = normalized;
        needs_update = true;
    }
    // Do NOT raise events.duplicate_window: shared-stream ownership + server
    // jetstream.limits.duplicate_window (often 2m) make aggressive raises fail with 10052.
    // Retry age is derived from the verified INFO window after this merge.
    if needs_update {
        updated.max_bytes = existing_max_bytes;
        updated.max_age = existing_max_age;
        match js.update_stream(updated).await {
            Ok(_) => {
                info!("Merged flow subjects into legacy events stream without reshaping retention");
            }
            Err(err) if nats_stream::update_refused(&err) => {
                nats_stream::require_stream_covers(js, "events", required_subjects)
                    .await
                    .map_err(anyhow::Error::from_boxed)?;
                warn!(
                    "stream 'events' configuration is managed elsewhere (update: {err}); using it as it is"
                );
            }
            Err(err) => return Err(err.into()),
        }
    }
    // Re-INFO for verified window (post-update config). Never invent a larger value.
    let mut events = js.get_stream("events").await?;
    let info = events.info().await?;
    // Legacy mode must not reshape shared retention, but no_ack=true makes every
    // publish wait for a timeout (no ACK). Fail closed with an actionable error.
    if info.config.no_ack {
        return Err(anyhow::anyhow!(
            "events stream has no_ack=true; flow-collector requires publish ACKs. \
             Fix the shared events stream (set no_ack=false) or migrate to stream_name=flows"
        ));
    }
    Ok(info.config.duplicate_window)
}

impl PendingPublish {
    fn from_outbound((subject, payload, ingress_at): OutboundFlow) -> Self {
        Self {
            subject,
            payload: bytes::Bytes::from(payload),
            msg_id: next_msg_id(),
            flow_count: 1,
            content_type: None,
            ingress_at,
            first_attempt_at: None,
            ever_ambiguous: false,
        }
    }

    #[cfg(test)]
    fn new(subject: String, payload: Vec<u8>) -> Self {
        Self::from_outbound((Arc::from(subject), payload, Instant::now()))
    }
}

/// Ambiguous requests held away from the ordinary retry queue until the
/// publishing connection has demonstrably moved off the generation that accepted
/// the original command. This prevents a failed reconnect barrier from
/// immediately sending a duplicate on the same generation.
#[derive(Debug)]
struct PublishQuarantine {
    generation: u64,
    saw_not_connected: bool,
    items: VecDeque<PendingPublish>,
}

impl PublishQuarantine {
    fn observes_new_generation(&mut self, push: Option<&PushClient>) -> bool {
        let (now, connected) = push
            .map(PushClient::connection_generation)
            .unwrap_or((0, false));
        observes_push_generation_change(
            self.generation,
            &mut self.saw_not_connected,
            connected,
            now,
        )
    }
}

fn merge_quarantine(quarantine: &mut Option<PublishQuarantine>, mut incoming: PublishQuarantine) {
    if let Some(existing) = quarantine.as_mut() {
        if incoming.generation > existing.generation {
            existing.generation = incoming.generation;
            existing.saw_not_connected = incoming.saw_not_connected;
        } else if incoming.generation == existing.generation {
            existing.saw_not_connected |= incoming.saw_not_connected;
        }
        existing.items.append(&mut incoming.items);
    } else {
        *quarantine = Some(incoming);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PublishDisposition {
    Transient,
    /// Explicit JetStream Response::Err (not wrong-last) — not stored; retry.
    Negative,
    /// TimedOut/BrokenPipe/Unauthorized after enqueue — may have been stored.
    Ambiguous,
    Permanent,
    /// Stream gone — not stored; re-ensure rather than drop while Ready.
    StreamMissing,
}

fn classify_push_error(err: &PushError) -> PublishDisposition {
    if err.is_stream_missing() {
        return PublishDisposition::StreamMissing;
    }
    match &err.kind {
        PushErrorKind::BrokerError {
            code,
            err_code,
            description,
        } => {
            if matches!(*err_code, 10070 | 10071)
                || (*code == 400 && description.contains("max_payload"))
            {
                PublishDisposition::Permanent
            } else {
                PublishDisposition::Negative
            }
        }
        PushErrorKind::PayloadTooLarge | PushErrorKind::InvalidInput(_) => {
            PublishDisposition::Permanent
        }
        PushErrorKind::Unauthorized(_)
        | PushErrorKind::Timeout
        | PushErrorKind::Disconnected
        | PushErrorKind::Io(_)
        | PushErrorKind::UnexpectedAck
        | PushErrorKind::Protocol(_) => {
            if err.was_attempted() {
                PublishDisposition::Ambiguous
            } else {
                PublishDisposition::Transient
            }
        }
        PushErrorKind::NoResponders => unreachable!("handled by PushError::is_stream_missing"),
    }
}

fn disposition_label(d: PublishDisposition) -> &'static str {
    match d {
        PublishDisposition::Transient => "transient",
        PublishDisposition::Negative => "negative",
        PublishDisposition::Ambiguous => "ambiguous",
        PublishDisposition::Permanent => "permanent",
        PublishDisposition::StreamMissing => "stream_missing",
    }
}

fn expire_old_retries(retry_q: &mut VecDeque<PendingPublish>, max_attempt_age: Duration) {
    let before = retry_q.len();
    retry_q.retain(|item| {
        if past_retry_horizon(item, max_attempt_age) {
            error!(
                "Dropping publish retry for subject {} id={} ({})",
                item.subject,
                item.msg_id,
                horizon_reason(item, max_attempt_age)
            );
            false
        } else {
            true
        }
    });
    let dropped = before.saturating_sub(retry_q.len());
    if dropped > 0 {
        warn!("Expired {} publish retries past horizon", dropped);
    }
}

fn append_retry_bounded(
    retry_q: &mut VecDeque<PendingPublish>,
    incoming: impl IntoIterator<Item = PendingPublish>,
    max_retry_queue: usize,
) {
    for item in incoming {
        if max_retry_queue == 0 {
            warn!("Publish retry queue disabled; dropping failed publish");
            continue;
        }
        if retry_q.len() >= max_retry_queue {
            warn!(
                "Publish retry queue full ({}); dropping oldest failed publish",
                max_retry_queue
            );
            retry_q.pop_front();
        }
        retry_q.push_back(item);
    }
}

fn update_retry_schedule(
    retry_q: &VecDeque<PendingPublish>,
    succeeded: usize,
    retryable: usize,
    next_retry_at: &mut Instant,
    retry_backoff: &mut Duration,
    max_backoff: Duration,
) {
    // Progress: at least one ACK -> process next chunk immediately. No progress
    // with retryable failures -> exponential backoff.
    if succeeded > 0 {
        *next_retry_at = Instant::now();
        if retry_q.is_empty() {
            *retry_backoff = Duration::from_millis(100);
        }
    } else if retryable > 0 || !retry_q.is_empty() {
        *retry_backoff = min(retry_backoff.saturating_mul(2), max_backoff);
        *next_retry_at = Instant::now() + *retry_backoff;
    } else {
        *retry_backoff = Duration::from_millis(100);
        *next_retry_at = Instant::now();
    }
}

static MSG_ID_SEQ: AtomicU64 = AtomicU64::new(1);
static PROCESS_START_NANOS: std::sync::OnceLock<u128> = std::sync::OnceLock::new();

fn process_start_nanos() -> u128 {
    *PROCESS_START_NANOS.get_or_init(|| {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    })
}

fn next_msg_id() -> String {
    // Stable across retries for JetStream de-duplication (Nats-Msg-Id).
    // Instance prefix avoids collisions after process restart within duplicate_window.
    let seq = MSG_ID_SEQ.fetch_add(1, Ordering::Relaxed);
    format!(
        "fc-{}-{}-{}",
        std::process::id(),
        process_start_nanos(),
        seq
    )
}

fn next_batch_msg_id(subject: &str, payload: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let seq = MSG_ID_SEQ.fetch_add(1, Ordering::Relaxed);
    let mut hasher = Sha256::new();
    hasher.update(std::process::id().to_be_bytes());
    hasher.update(process_start_nanos().to_be_bytes());
    hasher.update(seq.to_be_bytes());
    hasher.update(subject.as_bytes());
    hasher.update(b"\0");
    hasher.update(payload);
    let digest = hasher.finalize();
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut hex = [0u8; 32];
    for (i, &b) in digest[..16].iter().enumerate() {
        hex[i * 2] = HEX[(b >> 4) as usize];
        hex[i * 2 + 1] = HEX[(b & 0x0f) as usize];
    }
    format!("fcb-{}", std::str::from_utf8(&hex).expect("ascii hex"))
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct RehomeMarker {
    target_stream: String,
    subjects: Vec<String>,
}

fn rehome_state_path(config: &Config) -> PathBuf {
    if let Some(path) = &config.rehome_state_path {
        return path.clone();
    }
    if let Ok(path) = std::env::var("FLOW_COLLECTOR_REHOME_STATE_PATH") {
        return PathBuf::from(path);
    }
    // Writable in Helm (PVC at /var/lib/serviceradar), Docker, and packages.
    // Never default to /tmp: containers use readOnlyRootFilesystem and /tmp is
    // not durable across pod replacement.
    PathBuf::from("/var/lib/serviceradar/flow-collector-rehome.json")
}

/// Durable post-cutover ownership inventory (survives marker clear + stream delete).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct OwnershipInventory {
    stream: String,
    subjects: Vec<String>,
}

fn durable_owned_subjects(subjects: Vec<String>) -> Vec<String> {
    normalize_stream_subjects(
        subjects
            .into_iter()
            .filter(|subject| subject != DETACHED_SENTINEL_SUBJECT)
            .collect(),
    )
}

fn rollback_restore_subjects(
    required: &[String],
    pending_rehome: &[String],
    ownership: Option<&OwnershipInventory>,
) -> Vec<String> {
    let mut restore = required.to_vec();
    restore.extend(pending_rehome.iter().cloned());
    if let Some(inv) = ownership {
        restore.extend(inv.subjects.iter().cloned());
    }
    durable_owned_subjects(restore)
}

fn add_rollback_detach_source(
    sources: &mut Vec<(String, Vec<String>)>,
    stream: &str,
    subjects: &[String],
) {
    if stream.is_empty() || stream == "events" {
        return;
    }
    let subjects = durable_owned_subjects(subjects.to_vec());
    if subjects.is_empty() {
        return;
    }
    if let Some((_, existing)) = sources.iter_mut().find(|(name, _)| name == stream) {
        existing.extend(subjects);
        *existing = durable_owned_subjects(std::mem::take(existing));
    } else {
        sources.push((stream.to_string(), subjects));
    }
}

fn rollback_detach_sources(
    marker: Option<&RehomeMarker>,
    ownership: Option<&OwnershipInventory>,
) -> Vec<(String, Vec<String>)> {
    let mut sources = Vec::new();
    if let Some(marker) = marker {
        add_rollback_detach_source(&mut sources, &marker.target_stream, &marker.subjects);
    }
    if let Some(inv) = ownership {
        add_rollback_detach_source(&mut sources, &inv.stream, &inv.subjects);
    }
    sources
}

fn ownership_state_path(config: &Config) -> PathBuf {
    if let Ok(path) = std::env::var("FLOW_COLLECTOR_OWNERSHIP_PATH") {
        return PathBuf::from(path);
    }
    // Sibling of rehome marker on the same data PVC.
    let rehome = rehome_state_path(config);
    if let Some(parent) = rehome.parent() {
        return parent.join("flow-collector-ownership.json");
    }
    PathBuf::from("/var/lib/serviceradar/flow-collector-ownership.json")
}

fn write_ownership_inventory(path: &Path, inv: &OwnershipInventory) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).with_context(|| {
            format!(
                "failed to create ownership inventory dir {}",
                parent.display()
            )
        })?;
    }
    let persisted = OwnershipInventory {
        stream: inv.stream.clone(),
        subjects: durable_owned_subjects(inv.subjects.clone()),
    };
    let json =
        serde_json::to_vec_pretty(&persisted).context("failed to serialize ownership inventory")?;
    // Atomic replace: write temp + fsync + rename so a crash cannot leave a
    // truncated inventory after the rehome marker was cleared.
    let tmp = path.with_extension("json.tmp");
    {
        use std::io::Write;
        let mut f = fs::File::create(&tmp)
            .with_context(|| format!("failed to create ownership temp {}", tmp.display()))?;
        f.write_all(&json)
            .with_context(|| format!("failed to write ownership temp {}", tmp.display()))?;
        f.sync_all()
            .with_context(|| format!("failed to fsync ownership temp {}", tmp.display()))?;
    }
    fs::rename(&tmp, path).with_context(|| {
        format!(
            "failed to rename ownership inventory {} -> {}",
            tmp.display(),
            path.display()
        )
    })?;
    // Directory entry durability before any subsequent marker clear / NATS mutation.
    if let Some(parent) = path.parent() {
        fsync_dir(parent)?;
    }
    info!(
        "Wrote ownership inventory for stream '{}' ({} subject(s)) to {}",
        persisted.stream,
        persisted.subjects.len(),
        path.display()
    );
    Ok(())
}

fn load_ownership_inventory(path: &Path) -> Result<Option<OwnershipInventory>> {
    if !path.exists() {
        return Ok(None);
    }
    let data = fs::read(path)
        .with_context(|| format!("failed to read ownership inventory {}", path.display()))?;
    let mut inv: OwnershipInventory = serde_json::from_slice(&data)
        .with_context(|| format!("failed to parse ownership inventory {}", path.display()))?;
    inv.subjects = durable_owned_subjects(inv.subjects);
    Ok(Some(inv))
}

/// Also read by `main.rs` for `run_prometheus_server`'s `/readyz`
/// handler and the `--check-ready` exec probe, so every readiness check uses
/// the exact file `mark_publisher_ready`/`clear_publisher_ready` write below --
/// one source of truth for "where is the ready marker".
pub fn ready_marker_path(config: Option<&Config>) -> PathBuf {
    resolve_ready_marker_path(
        std::env::var("FLOW_COLLECTOR_READY_PATH").ok().as_deref(),
        config,
    )
}

fn resolve_ready_marker_path(env_override: Option<&str>, config: Option<&Config>) -> PathBuf {
    // Explicit env wins so operators/probes share one override knob.
    if let Some(path) = env_override
        && !path.is_empty()
    {
        return PathBuf::from(path);
    }
    if let Some(path) = config
        .and_then(|c| c.ready_state_path.as_ref())
        .filter(|p| !p.as_os_str().is_empty())
    {
        return path.clone();
    }
    // Fixed default must match Helm readinessProbe path.
    PathBuf::from("/var/lib/serviceradar/flow-collector.ready")
}

/// Derive post-attempt retry horizon from a **verified** stream duplicate_window,
/// then apply an operational cap so large preserved windows cannot HOL-block
/// fresh traffic for hours. Never invent a larger value than INFO reported.
/// Zero window ⇒ no server-side dedup ⇒ no safe re-publish after first attempt.
fn max_retry_age_from_window(window: Duration) -> Duration {
    if window.is_zero() {
        return Duration::ZERO;
    }
    // Keep margin under the dedup window for concurrent pass latency.
    let margin = Duration::from_secs(15).min(window / 4);
    let derived = window.saturating_sub(margin);
    let under_window = if derived.is_zero() {
        window / 2
    } else {
        derived
    };
    let cap = Duration::from_secs(MAX_OPERATIONAL_RETRY_AGE_SECS);
    under_window.min(cap).min(window)
}

#[derive(Debug)]
struct PushGenerationBarrierFailure {
    before: u64,
    saw_not_connected: bool,
    reconnect_enqueued: bool,
    reason: String,
}

impl std::fmt::Display for PushGenerationBarrierFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "{} (before={}, saw_not_connected={}, reconnect_enqueued={})",
            self.reason, self.before, self.saw_not_connected, self.reconnect_enqueued
        )
    }
}

impl PushGenerationBarrierFailure {
    fn can_quarantine(&self) -> bool {
        self.reconnect_enqueued
    }
}

fn observes_push_generation_change(
    before: u64,
    saw_not_connected: &mut bool,
    connected: bool,
    now: u64,
) -> bool {
    if !connected {
        *saw_not_connected = true;
        return false;
    }
    if before > 0 {
        now != before
    } else {
        *saw_not_connected && now > 0
    }
}

/// `request_reconnect` only flags the LocalSet worker and may race with an
/// already-queued write on the old socket. Hard-fail unless the worker actually
/// replaces its `jetstream_push::Publisher` socket and reaches a new connected
/// generation.
async fn force_reconnect_and_await_push_generation(
    push: &PushClient,
    timeout: Duration,
) -> std::result::Result<(), PushGenerationBarrierFailure> {
    let (before, before_connected) = push.connection_generation();
    let mut saw_not_connected = !before_connected;
    if push.is_closed() {
        return Err(PushGenerationBarrierFailure {
            before,
            saw_not_connected,
            reconnect_enqueued: false,
            reason: "jetstream-push worker closed before reconnect".to_string(),
        });
    }

    let mut rx = push.subscribe_generation();
    push.request_reconnect();

    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        let (now, connected) = *rx.borrow_and_update();
        if observes_push_generation_change(before, &mut saw_not_connected, connected, now) {
            info!("jetstream-push reconnected with new generation (before={before}, after={now})");
            return Ok(());
        }
        match tokio::time::timeout_at(deadline, rx.changed()).await {
            Ok(Ok(())) => continue,
            Ok(Err(_)) => {
                return Err(PushGenerationBarrierFailure {
                    before,
                    saw_not_connected,
                    reconnect_enqueued: false,
                    reason: "jetstream-push worker exited while awaiting reconnect".to_string(),
                });
            }
            Err(_) => {
                let (now, connected) = push.connection_generation();
                if observes_push_generation_change(before, &mut saw_not_connected, connected, now) {
                    info!(
                        "jetstream-push reconnected with new generation (before={before}, after={now})"
                    );
                    return Ok(());
                }
                return Err(PushGenerationBarrierFailure {
                    before,
                    saw_not_connected,
                    reconnect_enqueued: !push.is_closed(),
                    reason: format!(
                        "no observed jetstream-push generation change after request_reconnect (connected={connected}, gen={now})"
                    ),
                });
            }
        }
    }
}

fn ensure_parent_dir(path: &Path) -> Result<()> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        fs::create_dir_all(parent)
            .with_context(|| format!("create readiness dir {}", parent.display()))?;
    }
    Ok(())
}

fn write_not_ready_reason(ready_path: &Path, reason: &str) -> Result<()> {
    let path = crate::metrics::not_ready_reason_path(ready_path);
    ensure_parent_dir(&path)?;
    let text = crate::metrics::sanitize_not_ready_reason(reason);
    fs::write(&path, text.as_bytes()).with_context(|| {
        format!(
            "failed to write readiness reason {} (fail closed)",
            path.display()
        )
    })?;
    Ok(())
}

fn clear_publisher_ready(config: &Config, reason: &str) -> Result<()> {
    let path = ready_marker_path(Some(config));
    // Record the reason before removing the marker so a probe that races
    // this function still sees why the publisher is not ready.
    write_not_ready_reason(&path, reason)?;
    if path.exists() {
        fs::remove_file(&path).with_context(|| {
            format!(
                "failed to clear stale readiness marker {} (fail closed)",
                path.display()
            )
        })?;
    }
    Ok(())
}

fn mark_publisher_ready(config: &Config) -> Result<()> {
    let path = ready_marker_path(Some(config));
    ensure_parent_dir(&path)?;
    fs::write(&path, b"ready\n").with_context(|| {
        format!(
            "failed to write readiness marker {} (fail closed)",
            path.display()
        )
    })?;
    // The marker wins if both files exist. Remove the reason only after
    // the marker is in place.
    let reason_path = crate::metrics::not_ready_reason_path(&path);
    if reason_path.exists() {
        fs::remove_file(&reason_path).with_context(|| {
            format!(
                "failed to clear readiness reason {} (fail closed)",
                reason_path.display()
            )
        })?;
    }
    info!("Publisher ready marker written to {}", path.display());
    Ok(())
}

fn load_rehome_marker(path: &Path) -> Result<Option<RehomeMarker>> {
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(path)
        .with_context(|| format!("read rehome marker {}", path.display()))?;
    let mut marker: RehomeMarker = serde_json::from_str(&raw)
        .with_context(|| format!("parse rehome marker {}", path.display()))?;
    marker.subjects = durable_owned_subjects(marker.subjects);
    Ok(Some(marker))
}

fn write_rehome_marker(path: &Path, marker: &RehomeMarker) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("create rehome marker dir {}", parent.display()))?;
    }
    let persisted = RehomeMarker {
        target_stream: marker.target_stream.clone(),
        subjects: durable_owned_subjects(marker.subjects.clone()),
    };
    let raw = serde_json::to_string_pretty(&persisted)?;
    let tmp = path.with_extension("json.tmp");
    {
        use std::io::Write;
        let mut f = fs::File::create(&tmp)
            .with_context(|| format!("write rehome marker temp {}", tmp.display()))?;
        f.write_all(raw.as_bytes())?;
        f.sync_all()
            .with_context(|| format!("fsync rehome marker temp {}", tmp.display()))?;
    }
    fs::rename(&tmp, path).with_context(|| format!("persist rehome marker {}", path.display()))?;
    // Directory entry must survive power loss before remote NATS detach.
    if let Some(parent) = path.parent() {
        fsync_dir(parent)?;
    }
    Ok(())
}

/// Detach subjects from a JetStream stream (inverse of rehome attach).
async fn detach_subjects_from_stream(
    js: &jetstream::Context,
    stream_name: &str,
    subjects: &[String],
) -> Result<()> {
    if subjects.is_empty() {
        return Ok(());
    }
    let mut stream = match js.get_stream(stream_name).await {
        Ok(s) => s,
        Err(err) if is_stream_not_found(&err) => {
            info!("stream '{stream_name}' already absent during detach");
            return Ok(());
        }
        Err(err) => {
            return Err(anyhow::anyhow!(
                "failed to INFO stream '{stream_name}' during detach: {err}"
            ));
        }
    };
    let info = stream.info().await?;
    let mut updated = info.config.clone();
    let before = updated.subjects.len();
    updated
        .subjects
        .retain(|s| !subjects.iter().any(|d| d == s));
    if updated.subjects.len() == before {
        return Ok(());
    }
    // Keep at least one subject if stream would become empty — NATS may reject.
    if updated.subjects.is_empty() {
        warn!(
            "detach would empty stream '{stream_name}'; leaving placeholder subject {DETACHED_SENTINEL_SUBJECT}"
        );
        updated.subjects.push(DETACHED_SENTINEL_SUBJECT.to_string());
    }
    let removed = before.saturating_sub(updated.subjects.len());
    js.update_stream(updated).await?;
    info!("Detached {removed} subject(s) from stream '{stream_name}'");
    Ok(())
}

fn fsync_dir(dir: &Path) -> Result<()> {
    let f = fs::File::open(dir).with_context(|| format!("open dir for fsync {}", dir.display()))?;
    f.sync_all()
        .with_context(|| format!("fsync dir {}", dir.display()))?;
    Ok(())
}

fn clear_rehome_marker(path: &Path) {
    if path.exists()
        && let Err(err) = fs::remove_file(path)
    {
        warn!("Failed to clear rehome marker {}: {}", path.display(), err);
    }
}

async fn restore_subjects_to_events(js: &jetstream::Context, subjects: &[String]) -> Result<()> {
    if subjects.is_empty() {
        return Ok(());
    }

    let mut events = match js.get_stream("events").await {
        Ok(stream) => stream,
        Err(err) if is_stream_not_found(&err) => {
            return Err(anyhow::anyhow!(
                "events stream missing while restoring rehomed subjects: {err}"
            ));
        }
        Err(err) => {
            return Err(anyhow::anyhow!(
                "failed to INFO events stream during restore: {err}"
            ));
        }
    };

    let info = events.info().await?;
    let mut updated = info.config.clone();
    let mut changed = false;
    for subject in subjects {
        let covered = updated
            .subjects
            .iter()
            .any(|s| s == subject || subject_covers(s, subject));
        if !covered {
            updated.subjects.push(subject.clone());
            changed = true;
        }
    }

    let normalized = normalize_stream_subjects(updated.subjects.clone());
    if normalized != updated.subjects {
        updated.subjects = normalized;
        changed = true;
    }

    if changed {
        // Verify every requested subject is covered after normalize.
        for required in subjects {
            if !updated
                .subjects
                .iter()
                .any(|s| s == required || subject_covers(s, required))
            {
                return Err(anyhow::anyhow!(
                    "events stream missing required subject '{required}' after restore normalize"
                ));
            }
        }
        warn!(
            "Restoring {} flow subject(s) onto events after target stream ensure failed (normalized={:?})",
            subjects.len(),
            updated.subjects
        );
        js.update_stream(updated).await?;
    }
    Ok(())
}

/// Stream-config metadata key recording which component owns the shape
/// (`max_bytes`, replicas, retention) of a stream more than one component can
/// write. EventWriter reads it before deciding whether to reconcile.
pub(crate) const STREAM_OWNER_METADATA_KEY: &str = "serviceradar.owner";
/// The claim flow-collector records on the stream it owns.
pub(crate) const FLOW_COLLECTOR_OWNER: &str = "flow-collector";

/// Configured shape of the dedicated flows stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FlowsStreamShape {
    pub(crate) max_bytes: i64,
    pub(crate) max_age: Duration,
    pub(crate) replicas: usize,
}

/// One reconciled limit: its value on the server and the configured value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LimitChange<T> {
    pub(crate) before: T,
    pub(crate) after: T,
}

/// What flow-collector does to an existing flows stream: the full config to
/// send and a record of the claim and shape changes, for the log.
#[derive(Debug, Clone)]
pub(crate) struct FlowsStreamReconcile {
    pub(crate) config: jetstream::stream::Config,
    pub(crate) needs_update: bool,
    /// Bytes stored in the stream when it was read.
    pub(crate) stored_bytes: u64,
    /// `serviceradar.owner` before this reconcile; `None` for a legacy stream.
    pub(crate) previous_owner: Option<String>,
    pub(crate) max_bytes: Option<LimitChange<i64>>,
    pub(crate) max_age: Option<LimitChange<Duration>>,
    pub(crate) replicas: Option<LimitChange<usize>>,
}

impl FlowsStreamReconcile {
    /// True when the claim on the stream changes (legacy stream or another owner).
    pub(crate) fn claims(&self) -> bool {
        self.previous_owner.as_deref() != Some(FLOW_COLLECTOR_OWNER)
    }

    /// True when the new `max_bytes` is below the bytes stored, so JetStream
    /// evicts the oldest messages (discard-old) to fit.
    pub(crate) fn evicts_oldest(&self) -> bool {
        self.max_bytes.is_some_and(|change| {
            change.after > 0 && u64::try_from(change.after).is_ok_and(|a| a < self.stored_bytes)
        })
    }

    pub(crate) fn ownership_log_line(&self, stream_name: &str) -> Option<String> {
        if !self.claims() {
            return None;
        }
        let previous = self
            .previous_owner
            .as_deref()
            .map(|owner| format!("'{owner}'"))
            .unwrap_or_else(|| "none (legacy stream)".to_string());
        Some(format!(
            "Claiming stream '{stream_name}': {STREAM_OWNER_METADATA_KEY} {previous} -> '{FLOW_COLLECTOR_OWNER}'"
        ))
    }

    /// Before/after line for the shape reconcile, or `None` when nothing changes.
    pub(crate) fn shape_log_line(&self, stream_name: &str) -> Option<String> {
        if self.max_bytes.is_none() && self.max_age.is_none() && self.replicas.is_none() {
            return None;
        }
        let mut parts = Vec::new();
        if let Some(change) = self.max_bytes {
            parts.push(format!("max_bytes {} -> {}", change.before, change.after));
        }
        if let Some(change) = self.max_age {
            parts.push(format!("max_age {:?} -> {:?}", change.before, change.after));
        }
        if let Some(change) = self.replicas {
            parts.push(format!(
                "num_replicas {} -> {}",
                change.before, change.after
            ));
        }
        let eviction = if self.evicts_oldest() {
            "; discard-old: JetStream evicts the oldest messages to fit"
        } else {
            ""
        };
        Some(format!(
            "Reconciling stream '{stream_name}' (stored_bytes={}): {}{eviction}",
            self.stored_bytes,
            parts.join(", ")
        ))
    }
}

/// The owner recorded in a stream's metadata, if any.
pub(crate) fn stream_owner(config: &jetstream::stream::Config) -> Option<&str> {
    config
        .metadata
        .get(STREAM_OWNER_METADATA_KEY)
        .map(String::as_str)
}

/// Decide how flow-collector reconciles an existing flows stream.
///
/// flow-collector owns this stream's shape while it runs (D6): it records its
/// claim in `serviceradar.owner`, overriding an `event-writer` claim and claiming
/// a legacy stream with no metadata, and reconciles `max_bytes`, `max_age` and
/// `num_replicas` to the configured values in the same update. The stream is a
/// discard-old buffer, so `max_bytes` is reconciled even when it is below the
/// bytes stored: JetStream evicts the oldest messages. Subjects are only ever
/// added (union with `target_subjects`), never dropped, and other metadata keys
/// are kept.
pub(crate) fn reconcile_existing_flows_stream(
    existing: &jetstream::stream::Config,
    stored_bytes: u64,
    target_subjects: &[String],
    desired: FlowsStreamShape,
) -> FlowsStreamReconcile {
    let mut updated_config = existing.clone();
    let mut needs_update = false;
    let previous_owner = stream_owner(existing).map(str::to_string);

    if previous_owner.as_deref() != Some(FLOW_COLLECTOR_OWNER) {
        updated_config.metadata.insert(
            STREAM_OWNER_METADATA_KEY.to_string(),
            FLOW_COLLECTOR_OWNER.to_string(),
        );
        needs_update = true;
    }

    for required in target_subjects {
        let already_covered = updated_config
            .subjects
            .iter()
            .any(|s| s == required || subject_covers(s, required));
        if !already_covered {
            updated_config.subjects.push(required.clone());
            needs_update = true;
        }
    }
    // Re-normalize after union in case wildcards + exacts both present.
    let normalized = normalize_stream_subjects(updated_config.subjects.clone());
    if normalized != updated_config.subjects {
        updated_config.subjects = normalized;
        needs_update = true;
    }

    let mut replicas_change = None;
    if updated_config.num_replicas != desired.replicas {
        replicas_change = Some(LimitChange {
            before: updated_config.num_replicas,
            after: desired.replicas,
        });
        updated_config.num_replicas = desired.replicas;
        needs_update = true;
    }

    let mut max_bytes_change = None;
    if updated_config.max_bytes != desired.max_bytes {
        max_bytes_change = Some(LimitChange {
            before: updated_config.max_bytes,
            after: desired.max_bytes,
        });
        updated_config.max_bytes = desired.max_bytes;
        needs_update = true;
    }

    let mut max_age_change = None;
    if updated_config.max_age != desired.max_age {
        max_age_change = Some(LimitChange {
            before: updated_config.max_age,
            after: desired.max_age,
        });
        updated_config.max_age = desired.max_age;
        needs_update = true;
    }

    if updated_config.retention != RetentionPolicy::Limits {
        updated_config.retention = RetentionPolicy::Limits;
        needs_update = true;
    }
    if updated_config.discard != DiscardPolicy::Old {
        updated_config.discard = DiscardPolicy::Old;
        needs_update = true;
    }
    if updated_config.storage != StorageType::File {
        updated_config.storage = StorageType::File;
        needs_update = true;
    }

    // Publisher correctness requires publish ACKs. no_ack=true stores
    // messages but never ACKs, so every flow falls into the ambiguous path.
    if updated_config.no_ack {
        info!(
            "Updating stream '{}' no_ack from true to false (publisher requires ACKs)",
            updated_config.name
        );
        updated_config.no_ack = false;
        needs_update = true;
    }

    // Use the post-update max_age (may have just been changed above).
    let effective_max_age = updated_config.max_age;
    let desired_dup = clamp_duplicate_window(
        Duration::from_secs(PREFERRED_DUPLICATE_WINDOW_SECS),
        effective_max_age,
    );
    if updated_config.duplicate_window != desired_dup
        && (updated_config.duplicate_window < desired_dup
            || updated_config.duplicate_window > effective_max_age && !effective_max_age.is_zero())
    {
        info!(
            "Updating stream '{}' duplicate_window from {:?} to {:?} (max_age={:?})",
            updated_config.name, updated_config.duplicate_window, desired_dup, effective_max_age
        );
        updated_config.duplicate_window = desired_dup;
        needs_update = true;
    }

    FlowsStreamReconcile {
        config: updated_config,
        needs_update,
        stored_bytes,
        previous_owner,
        max_bytes: max_bytes_change,
        max_age: max_age_change,
        replicas: replicas_change,
    }
}

/// Warn when the server did not keep the claim (NATS older than 2.10 drops
/// stream metadata); publishing still works, but EventWriter cannot see the
/// claim and may later reconcile the stream to its fallback.
fn warn_if_claim_missing(stream_name: &str, verified: &jetstream::stream::Config) {
    if stream_owner(verified) != Some(FLOW_COLLECTOR_OWNER) {
        warn!(
            "stream '{stream_name}' does not record {STREAM_OWNER_METADATA_KEY}={FLOW_COLLECTOR_OWNER} \
             after reconcile (found {:?}); the NATS server may predate stream metadata (2.10)",
            stream_owner(verified)
        );
    }
}

/// Config for a flows stream flow-collector creates, carrying its claim.
pub(crate) fn new_flows_stream_config(
    stream_name: &str,
    target_subjects: &[String],
    shape: FlowsStreamShape,
) -> jetstream::stream::Config {
    jetstream::stream::Config {
        name: stream_name.to_string(),
        subjects: target_subjects.to_vec(),
        storage: StorageType::File,
        retention: RetentionPolicy::Limits,
        discard: DiscardPolicy::Old,
        max_bytes: shape.max_bytes,
        max_age: shape.max_age,
        num_replicas: shape.replicas,
        no_ack: false,
        // Preferred window (≤ max_age). Server jetstream.limits.duplicate_window
        // (often 2m) may reject larger values with 10052 — fall back below.
        duplicate_window: clamp_duplicate_window(
            Duration::from_secs(PREFERRED_DUPLICATE_WINDOW_SECS),
            shape.max_age,
        ),
        metadata: std::collections::HashMap::from([(
            STREAM_OWNER_METADATA_KEY.to_string(),
            FLOW_COLLECTOR_OWNER.to_string(),
        )]),
        ..Default::default()
    }
}

/// Creates or reconciles the flows stream so that it covers `target_subjects`.
/// When the broker refuses the update, the stream stays as it is and only has to
/// cover `published_subjects`: the subjects this collector publishes to or still
/// has to move off `events`, without those it only remembers from an earlier start.
///
/// Returns the subjects to record as owned: those on the stream and, after a
/// refused update, also the target subjects it does not cover yet, so that a
/// later start can still add them.
async fn ensure_flows_stream(
    js: &jetstream::Context,
    stream_name: &str,
    target_subjects: &[String],
    published_subjects: &[String],
    max_bytes: i64,
    max_age: Duration,
    replicas: usize,
) -> Result<(Duration, Vec<String>)> {
    match js.get_stream(stream_name).await {
        Ok(mut existing_stream) => {
            let info = existing_stream.info().await?;
            let plan = reconcile_existing_flows_stream(
                &info.config,
                info.state.bytes,
                target_subjects,
                FlowsStreamShape {
                    max_bytes,
                    max_age,
                    replicas,
                },
            );
            if let Some(line) = plan.ownership_log_line(stream_name) {
                info!("{line}");
            }
            if let Some(line) = plan.shape_log_line(stream_name) {
                if plan.evicts_oldest() {
                    warn!("{line}");
                } else {
                    info!("{line}");
                }
            }

            let mut refused = None;
            if plan.needs_update {
                // The claim and the shape travel in this one update, so they land together.
                // If server rejects duplicate_window (server limit), retry without raising it.
                match js.update_stream(plan.config.clone()).await {
                    Ok(_) => {}
                    Err(err) if nats_stream::update_refused(&err) => refused = Some(err),
                    Err(err) => {
                        warn!(
                            "stream '{}' update failed ({err}); retrying without duplicate_window change",
                            stream_name
                        );
                        let mut fallback = plan.config.clone();
                        // Restore prior window from INFO we started with
                        fallback.duplicate_window = info.config.duplicate_window;
                        js.update_stream(fallback).await?;
                    }
                }
            }
            let required_subjects = if refused.is_some() {
                published_subjects
            } else {
                target_subjects
            };
            let mut verified = js.get_stream(stream_name).await?;
            let verified_info = verified.info().await?;
            for required in required_subjects {
                if !verified_info
                    .config
                    .subjects
                    .iter()
                    .any(|s| subject_covers(s, required) || s == required)
                {
                    return Err(anyhow::anyhow!(
                        "stream '{stream_name}' missing required subject '{required}' after update"
                    ));
                }
            }
            if verified_info.config.no_ack {
                return Err(anyhow::anyhow!(
                    "stream '{stream_name}' has no_ack=true after reconcile; publisher requires publish ACKs"
                ));
            }
            // Verified INFO subjects (includes pre-existing extensions not in target).
            let mut owned_subjects = verified_info.config.subjects.clone();
            match refused {
                Some(err) => {
                    warn!(
                        "stream '{stream_name}' configuration is managed elsewhere (update: {err}); using it as it is"
                    );
                    for subject in target_subjects {
                        if !owned_subjects.iter().any(|s| subject_covers(s, subject)) {
                            owned_subjects.push(subject.clone());
                        }
                    }
                }
                None => warn_if_claim_missing(stream_name, &verified_info.config),
            }
            Ok((verified_info.config.duplicate_window, owned_subjects))
        }
        Err(err) if is_stream_not_found(&err) => {
            let stream_config = new_flows_stream_config(
                stream_name,
                target_subjects,
                FlowsStreamShape {
                    max_bytes,
                    max_age,
                    replicas,
                },
            );
            info!(
                "Creating stream '{stream_name}' claimed {STREAM_OWNER_METADATA_KEY}={FLOW_COLLECTOR_OWNER} \
                 (max_bytes={max_bytes}, max_age={max_age:?}, num_replicas={replicas})"
            );
            // Prefer create_stream over get_or_create: get_or_create can return an
            // existing handle without applying our config when races occur.
            // If preferred window exceeds server limit, fall back to omit (server default).
            if let Err(err) = js.create_stream(stream_config.clone()).await {
                warn!(
                    "create stream '{}' with preferred duplicate_window failed ({err}); using server default",
                    stream_name
                );
                let mut fallback = stream_config;
                fallback.duplicate_window = Duration::ZERO; // server default
                js.create_stream(fallback).await.map_err(|err| {
                    anyhow::anyhow!(
                        "stream '{stream_name}' for subjects {target_subjects:?} could not be created: {err}"
                    )
                })?;
            }
            let mut verified = js.get_stream(stream_name).await?;
            let verified_info = verified.info().await?;
            for required in target_subjects {
                if !verified_info
                    .config
                    .subjects
                    .iter()
                    .any(|s| subject_covers(s, required) || s == required)
                {
                    return Err(anyhow::anyhow!(
                        "stream '{stream_name}' missing required subject '{required}' after create"
                    ));
                }
            }
            if verified_info.config.no_ack {
                return Err(anyhow::anyhow!(
                    "stream '{stream_name}' has no_ack=true after create; publisher requires publish ACKs"
                ));
            }
            warn_if_claim_missing(stream_name, &verified_info.config);
            Ok((
                verified_info.config.duplicate_window,
                verified_info.config.subjects.clone(),
            ))
        }
        Err(err) => Err(anyhow::anyhow!(
            "failed to INFO stream '{stream_name}': {err}"
        )),
    }
}

fn is_stream_not_found(err: &async_nats::jetstream::context::GetStreamError) -> bool {
    use async_nats::jetstream::context::GetStreamErrorKind;
    match err.kind() {
        GetStreamErrorKind::JetStream(js_err) => js_err.code() == 404,
        _ => {
            let msg = err.to_string().to_ascii_lowercase();
            msg.contains("not found") || msg.contains("no stream")
        }
    }
}

/// Drop subjects covered by a broader pattern so NATS does not reject
/// self-overlapping stream subject lists (e.g. `flows.raw.>` + `flows.raw.netflow`).
pub(crate) fn normalize_stream_subjects(subjects: Vec<String>) -> Vec<String> {
    let mut subjects = subjects;
    subjects.sort();
    subjects.dedup();
    let copy = subjects.clone();
    subjects
        .into_iter()
        .filter(|subject| {
            !copy
                .iter()
                .any(|other| other != subject && subject_covers(other, subject))
        })
        .collect()
}

/// Returns true when every subject matched by `narrower` is also matched by `broader`
/// under NATS subject filter language (`*` = one token, `>` = one or more tokens at end).
pub(crate) fn subject_covers(broader: &str, narrower: &str) -> bool {
    if broader == narrower {
        return true;
    }
    let broader_tokens: Vec<&str> = broader.split('.').collect();
    let narrower_tokens: Vec<&str> = narrower.split('.').collect();
    pattern_covers_pattern(&broader_tokens, &narrower_tokens)
}

fn pattern_covers_pattern(broader: &[&str], narrower: &[&str]) -> bool {
    let mut bi = 0;
    let mut ni = 0;

    while bi < broader.len() {
        match broader[bi] {
            ">" => {
                // `>` must be the final token and covers one or more remaining tokens.
                return bi == broader.len() - 1 && ni < narrower.len();
            }
            "*" => {
                // `*` covers exactly one token. It does not cover `>` (multi-token).
                if ni >= narrower.len() {
                    return false;
                }
                if narrower[ni] == ">" {
                    return false;
                }
                bi += 1;
                ni += 1;
            }
            lit => {
                if ni >= narrower.len() {
                    return false;
                }
                match narrower[ni] {
                    ">" | "*" => return false,
                    nlit if nlit == lit => {
                        bi += 1;
                        ni += 1;
                    }
                    _ => return false,
                }
            }
        }
    }

    ni == narrower.len()
}

pub(crate) fn is_rehomeable_flow_subject(subject: &str, required_subjects: &[String]) -> bool {
    if subject.starts_with("flows.raw.") {
        return true;
    }
    // Host-slice subjects are only rehomeable when explicitly configured; the
    // attribution joiner path is not part of this change (see OpenSpec).
    subject.starts_with("flow.host-slice.") && required_subjects.iter().any(|req| req == subject)
}

/// True when a NATS **wildcard** filter intersects the protected namespaces
/// `flows.raw.>` or `flow.host-slice.>` (symbolic intersection, not finite probes).
/// Concrete leaves are not "overlap filters" and return false.
pub(crate) fn pattern_overlaps_flow_namespace(filter: &str) -> bool {
    if filter.is_empty() {
        return false;
    }
    // Concrete subjects (no whole-token wildcards) are exact ownership claims.
    if exact_nats_subject(filter) {
        return false;
    }
    nats_filters_intersect(filter, "flows.raw.>")
        || nats_filters_intersect(filter, "flow.host-slice.>")
}

/// True when there exists at least one concrete subject matched by both filters.
pub(crate) fn nats_filters_intersect(a: &str, b: &str) -> bool {
    let a: Vec<&str> = a.split('.').collect();
    let b: Vec<&str> = b.split('.').collect();
    filter_tokens_intersect(&a, &b)
}

fn filter_tokens_intersect(a: &[&str], b: &[&str]) -> bool {
    if a.is_empty() && b.is_empty() {
        return true;
    }
    if a.is_empty() || b.is_empty() {
        return false;
    }
    let (ha, ta) = (a[0], &a[1..]);
    let (hb, tb) = (b[0], &b[1..]);
    match (ha, hb) {
        // Final `>` matches one or more remaining tokens on the other side.
        (">", _) if a.len() == 1 => !b.is_empty(),
        (_, ">") if b.len() == 1 => !a.is_empty(),
        // `>` not terminal is not valid NATS — treat as non-intersecting.
        (">", _) | (_, ">") => false,
        // `*` matches exactly one token (literal, `*`, but not multi-token `>`).
        ("*", _) | (_, "*") => filter_tokens_intersect(ta, tb),
        (la, lb) if la == lb => filter_tokens_intersect(ta, tb),
        _ => false,
    }
}

/// Protocol-safe concrete NATS subject with no wildcard tokens.
pub(crate) fn exact_nats_subject(subject: &str) -> bool {
    is_protocol_valid_nats_subject(subject)
        && subject
            .split('.')
            .all(|t| !t.is_empty() && t != "*" && t != ">")
}

/// Protocol framing plus NATS filter grammar. Wildcards are recognized only
/// when `*` or `>` occupies a whole token; embedded characters remain literal.
/// A whole-token `>` must be terminal.
pub(crate) fn is_protocol_valid_nats_subject(subject: &str) -> bool {
    let bytes = subject.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    if bytes[0] == b'.'
        || bytes[bytes.len() - 1] == b'.'
        || subject.contains("..")
        || bytes
            .iter()
            .any(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
    {
        return false;
    }

    let tokens: Vec<&str> = subject.split('.').collect();
    tokens
        .iter()
        .enumerate()
        .all(|(index, token)| *token != ">" || index == tokens.len() - 1)
}

/// Listener publish subjects must be concrete and protocol-valid.
pub(crate) fn is_valid_listener_publish_subject(subject: &str) -> bool {
    exact_nats_subject(subject)
}

#[cfg(test)]
#[path = "publisher_stream_permission_tests.rs"]
mod stream_permission_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn rehome_marker_round_trip() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!("rehome-marker-test-{nanos}.json"));
        let marker = RehomeMarker {
            target_stream: "flows".to_string(),
            subjects: vec![
                DETACHED_SENTINEL_SUBJECT.to_string(),
                "flows.raw.ipfix".to_string(),
                "flows.raw.netflow".to_string(),
            ],
        };
        write_rehome_marker(&path, &marker).unwrap();
        let loaded = load_rehome_marker(&path).unwrap().expect("marker present");
        assert_eq!(loaded.target_stream, "flows");
        assert_eq!(
            loaded.subjects,
            vec![
                "flows.raw.ipfix".to_string(),
                "flows.raw.netflow".to_string()
            ]
        );
        clear_rehome_marker(&path);
        assert!(load_rehome_marker(&path).unwrap().is_none());
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn clear_writes_a_sibling_reason_and_mark_removes_it() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("flow-collector-ready-reason-{nanos}"));
        std::fs::create_dir_all(&dir).unwrap();
        let ready = dir.join("flow-collector.ready");
        let config: Config = serde_json::from_value(serde_json::json!({
            "nats_url": "nats://127.0.0.1:4222",
            "stream_name": "flows",
            "ready_state_path": ready,
            "listeners": []
        }))
        .unwrap();
        let marker = ready_marker_path(Some(&config));
        let reason_path = crate::metrics::not_ready_reason_path(&marker);
        std::fs::write(&marker, b"ready\n").unwrap();

        clear_publisher_ready(&config, "subjects\toverlap\r\nwith an existing stream").unwrap();
        assert!(!marker.exists());
        assert_eq!(
            std::fs::read_to_string(&reason_path).unwrap(),
            "subjects overlap with an existing stream"
        );

        clear_publisher_ready(&config, " \n\t ").unwrap();
        assert_eq!(
            std::fs::read_to_string(&reason_path).unwrap(),
            crate::metrics::NOT_READY_REASON_FALLBACK
        );

        mark_publisher_ready(&config).unwrap();
        assert_eq!(std::fs::read_to_string(&marker).unwrap(), "ready\n");
        assert!(!reason_path.exists());

        let _ = std::fs::remove_file(&marker);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn resolve_ready_marker_path_precedence_and_empty_handling() {
        let default_path = PathBuf::from("/var/lib/serviceradar/flow-collector.ready");
        let cfg_with_path: Config = serde_json::from_value(serde_json::json!({
            "nats_url": "nats://127.0.0.1:4222",
            "stream_name": "flows",
            "ready_state_path": "/custom/from-config.ready",
            "listeners": []
        }))
        .unwrap();
        let cfg_empty_path: Config = serde_json::from_value(serde_json::json!({
            "nats_url": "nats://127.0.0.1:4222",
            "stream_name": "flows",
            "ready_state_path": "",
            "listeners": []
        }))
        .unwrap();

        assert_eq!(
            resolve_ready_marker_path(Some("/custom/from-env.ready"), Some(&cfg_with_path)),
            PathBuf::from("/custom/from-env.ready")
        );
        assert_eq!(
            resolve_ready_marker_path(Some("/custom/from-env.ready"), None),
            PathBuf::from("/custom/from-env.ready")
        );
        assert_eq!(
            resolve_ready_marker_path(Some(""), Some(&cfg_with_path)),
            PathBuf::from("/custom/from-config.ready")
        );
        assert_eq!(resolve_ready_marker_path(Some(""), None), default_path);
        assert_eq!(
            resolve_ready_marker_path(None, Some(&cfg_with_path)),
            PathBuf::from("/custom/from-config.ready")
        );
        assert_eq!(
            resolve_ready_marker_path(None, Some(&cfg_empty_path)),
            default_path
        );
        assert_eq!(resolve_ready_marker_path(None, None), default_path);
    }

    #[test]
    fn clamp_duplicate_window_respects_max_age() {
        assert_eq!(
            clamp_duplicate_window(Duration::from_secs(120), Duration::from_secs(60)),
            Duration::from_secs(60)
        );
        assert_eq!(
            clamp_duplicate_window(Duration::from_secs(120), Duration::ZERO),
            Duration::from_secs(120)
        );
        assert_eq!(
            clamp_duplicate_window(Duration::from_secs(60), Duration::from_secs(120)),
            Duration::from_secs(60)
        );
    }

    #[test]
    fn max_retry_age_never_exceeds_verified_window_or_operational_cap() {
        assert_eq!(max_retry_age_from_window(Duration::ZERO), Duration::ZERO);
        let age_60 = max_retry_age_from_window(Duration::from_secs(60));
        assert!(age_60 < Duration::from_secs(60));
        assert!(age_60 > Duration::ZERO);
        let age_120 = max_retry_age_from_window(Duration::from_secs(120));
        assert!(age_120 <= Duration::from_secs(MAX_OPERATIONAL_RETRY_AGE_SECS));
        assert!(age_120 <= Duration::from_secs(105));
        // Multi-hour preserved windows must not become multi-hour HOL blocks.
        let age_day = max_retry_age_from_window(Duration::from_secs(86_400));
        assert_eq!(age_day, Duration::from_secs(MAX_OPERATIONAL_RETRY_AGE_SECS));
    }

    #[test]
    fn classify_push_error_distinguishes_pre_and_post_enqueue_outcomes() {
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::Timeout)),
            PublishDisposition::Ambiguous
        );
        assert_eq!(
            classify_push_error(&PushError::pre_enqueue(PushErrorKind::Timeout)),
            PublishDisposition::Transient
        );
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::Disconnected)),
            PublishDisposition::Ambiguous
        );
        assert_eq!(
            classify_push_error(&PushError::pre_enqueue(PushErrorKind::Disconnected)),
            PublishDisposition::Transient
        );
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::Unauthorized(
                "revoked".into()
            ))),
            PublishDisposition::Ambiguous
        );
        assert_eq!(
            classify_push_error(&PushError::pre_enqueue(PushErrorKind::Unauthorized(
                "revoked".into()
            ))),
            PublishDisposition::Transient
        );
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::NoResponders)),
            PublishDisposition::StreamMissing
        );
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::BrokerError {
                code: 404,
                err_code: 10059,
                description: "stream not found".into(),
            })),
            PublishDisposition::StreamMissing
        );
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::BrokerError {
                code: 400,
                err_code: 10060,
                description: "wrong expected stream".into(),
            })),
            PublishDisposition::StreamMissing
        );
        assert_eq!(
            classify_push_error(&PushError::pre_enqueue(PushErrorKind::PayloadTooLarge)),
            PublishDisposition::Permanent
        );
        assert_eq!(
            classify_push_error(&PushError::post_enqueue(PushErrorKind::BrokerError {
                code: 503,
                err_code: 10023,
                description: "insufficient resources".into(),
            })),
            PublishDisposition::Negative
        );
    }

    #[test]
    fn security_mode_none_ignores_retained_tls_paths() {
        let sec = SecurityConfig {
            mode: SecurityMode::None,
            cert_dir: Some("/etc/serviceradar/certs".into()),
            cert_policy_file: None,
            cert_policy_local_leaf_file: None,
            tls: Some(crate::config::TlsConfig {
                ca_file: Some("root.pem".into()),
                cert_file: Some("flow.pem".into()),
                key_file: Some("flow-key.pem".into()),
            }),
        };
        assert_eq!(resolved_nats_tls_paths(Some(&sec)), (None, None, None));
    }

    #[test]
    fn ever_ambiguous_preserves_horizon_after_clear() {
        let mut item = PendingPublish::new("flows.raw.netflow".into(), vec![1]);
        item = item.mark_ambiguous_at(Instant::now());
        item = item.clear_attempt_if_certain();
        assert!(item.first_attempt_at.is_some());
        assert!(item.ever_ambiguous);
        assert!(!past_retry_horizon(&item, Duration::from_secs(90)));
    }

    #[tokio::test]
    async fn ack_err_stamps_first_attempt_at_submission_time() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (_stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let _ = stream.write_all(
                    b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
                );
                let _ = stream.flush();
                let mut reader = BufReader::new(stream.try_clone().expect("clone"));
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    if line.trim().starts_with("PING") {
                        let _ = stream.write_all(b"PONG\r\n");
                        let _ = stream.flush();
                        break;
                    }
                    line.clear();
                }
                let _ = stop_rx.recv();
            }
        });

        let push = PushClient::connect(
            PushClientOptions::from_publisher_configs(
                "flow-test-attempt-ts",
                vec![jetstream_push::PublisherConfig::plain(addr)],
            )
            .unwrap(),
        )
        .await
        .expect("connect");

        let mut items = VecDeque::from([PendingPublish::new("flows.raw.test".into(), vec![1])]);
        let mut scratch = PublishScratch::new();
        let before_submit = Instant::now();
        let mut observed = None;
        submit_and_drain_group(
            &push,
            b"flows",
            None,
            Duration::from_millis(200),
            Duration::from_secs(90),
            &mut scratch,
            || true,
            || items.pop_front(),
            |event| {
                if let GroupEvent::AckErr(item, err, submitted_at) = event {
                    let completed_at = Instant::now();
                    let stamped = item.mark_ambiguous_at(submitted_at);
                    observed = Some((err, stamped.first_attempt_at.unwrap(), completed_at));
                }
            },
        )
        .await;

        let (err, first_attempt_at, completed_at) = observed.expect("expected AckErr timeout");
        assert_eq!(err.kind, PushErrorKind::Timeout);
        assert!(err.was_attempted());
        assert!(first_attempt_at >= before_submit);
        assert!(
            completed_at.saturating_duration_since(first_attempt_at) >= Duration::from_millis(150),
            "first_attempt_at must be stamped at submission, not after ack_timeout"
        );
    }

    #[test]
    fn merge_quarantine_preserves_existing_items_and_generation_barrier() {
        let mut first = VecDeque::new();
        first.push_back(PendingPublish::new("flows.raw.a".into(), vec![1]));
        let mut second = VecDeque::new();
        second.push_back(PendingPublish::new("flows.raw.b".into(), vec![2]));
        let mut third = VecDeque::new();
        third.push_back(PendingPublish::new("flows.raw.c".into(), vec![3]));

        let mut quarantine = None;
        merge_quarantine(
            &mut quarantine,
            PublishQuarantine {
                generation: 2,
                saw_not_connected: true,
                items: first,
            },
        );
        // Same-generation quarantine keeps all prior items and the observed disconnect.
        merge_quarantine(
            &mut quarantine,
            PublishQuarantine {
                generation: 2,
                saw_not_connected: false,
                items: second,
            },
        );
        let held = quarantine.as_ref().expect("quarantine present");
        assert_eq!(held.generation, 2);
        assert!(held.saw_not_connected);
        let subjects: Vec<&str> = held.items.iter().map(|i| i.subject.as_ref()).collect();
        assert_eq!(subjects, vec!["flows.raw.a", "flows.raw.b"]);

        // Advancing to a newer generation resets the disconnect flag while preserving items.
        merge_quarantine(
            &mut quarantine,
            PublishQuarantine {
                generation: 3,
                saw_not_connected: false,
                items: third,
            },
        );
        let held = quarantine.as_mut().expect("quarantine present");
        assert_eq!(held.generation, 3);
        assert!(!held.saw_not_connected);
        assert!(!observes_push_generation_change(
            held.generation,
            &mut held.saw_not_connected,
            true,
            3
        ));
        let subjects: Vec<&str> = held.items.iter().map(|i| i.subject.as_ref()).collect();
        assert_eq!(subjects, vec!["flows.raw.a", "flows.raw.b", "flows.raw.c"]);
    }

    #[test]
    fn pattern_overlaps_flow_namespace_symbolic() {
        assert!(pattern_overlaps_flow_namespace("flows.>"));
        assert!(pattern_overlaps_flow_namespace("flows.raw.>"));
        assert!(pattern_overlaps_flow_namespace("*.>"));
        assert!(pattern_overlaps_flow_namespace("*.raw.>"));
        assert!(pattern_overlaps_flow_namespace("*.*.>"));
        assert!(pattern_overlaps_flow_namespace("flow.>"));
        assert!(pattern_overlaps_flow_namespace(">"));
        // Non-probe extensions / mid-token patterns must still intersect.
        assert!(pattern_overlaps_flow_namespace("flows.*.vendor"));
        assert!(pattern_overlaps_flow_namespace("flows.raw.custom.>"));
        assert!(pattern_overlaps_flow_namespace("flow.*.vendor"));
        assert!(!pattern_overlaps_flow_namespace("logs.>"));
        assert!(!pattern_overlaps_flow_namespace("events.>"));
        // Concrete leaves are not wildcard overlap filters.
        assert!(!pattern_overlaps_flow_namespace("flows.raw.netflow"));
        assert!(!pattern_overlaps_flow_namespace("flow.host-slice.agent-1"));
    }

    #[test]
    fn nats_filters_intersect_extension_patterns() {
        assert!(nats_filters_intersect("flows.*.vendor", "flows.raw.>"));
        assert!(nats_filters_intersect("flows.raw.custom.>", "flows.raw.>"));
        assert!(nats_filters_intersect("flow.*.vendor", "flow.host-slice.>"));
        assert!(!nats_filters_intersect("logs.>", "flows.raw.>"));
        assert!(!nats_filters_intersect("events.>", "flows.raw.>"));
    }

    #[test]
    fn exact_nats_subject_rejects_whitespace() {
        assert!(exact_nats_subject("flows.raw.netflow"));
        assert!(!exact_nats_subject("flows.raw.bad subject"));
        assert!(!exact_nats_subject("flows.raw.\tnetflow"));
        assert!(!exact_nats_subject(""));
        assert!(!exact_nats_subject(".flows.raw"));
        assert!(!exact_nats_subject("flows.raw."));
        assert!(!exact_nats_subject("flows..raw"));
    }

    #[test]
    fn nats_filter_grammar_treats_only_whole_tokens_as_wildcards() {
        for valid in [
            "logs.*.vendor",
            "logs.vendor.>",
            "logs.vendor>.tail",
            "logs.vend*or",
            "*",
            ">",
        ] {
            assert!(is_protocol_valid_nats_subject(valid), "{valid}");
        }
        for invalid in ["logs.>.vendor", "logs.>.>"] {
            assert!(!is_protocol_valid_nats_subject(invalid), "{invalid}");
        }
        assert!(exact_nats_subject("flows.raw.vendor*name"));
        assert!(exact_nats_subject("flows.raw.vendor>name"));
        assert!(!exact_nats_subject("flows.raw.*"));
        assert!(!exact_nats_subject("flows.raw.>"));
    }

    #[test]
    fn generation_barrier_never_releases_on_same_connected_generation() {
        let mut saw_not_connected = false;
        assert!(!observes_push_generation_change(
            1,
            &mut saw_not_connected,
            true,
            1
        ));
        assert!(!observes_push_generation_change(
            1,
            &mut saw_not_connected,
            false,
            1
        ));
        assert!(saw_not_connected);
        assert!(!observes_push_generation_change(
            1,
            &mut saw_not_connected,
            true,
            1
        ));
        assert!(observes_push_generation_change(
            1,
            &mut saw_not_connected,
            true,
            2
        ));

        let mut no_baseline_transition = false;
        assert!(!observes_push_generation_change(
            0,
            &mut no_baseline_transition,
            true,
            1
        ));
        assert!(!observes_push_generation_change(
            0,
            &mut no_baseline_transition,
            false,
            0
        ));
        assert!(observes_push_generation_change(
            0,
            &mut no_baseline_transition,
            true,
            1
        ));
    }

    #[test]
    fn reconnect_command_failure_is_fatal_not_quarantinable() {
        let terminal = PushGenerationBarrierFailure {
            before: 1,
            saw_not_connected: false,
            reconnect_enqueued: false,
            reason: "jetstream-push worker closed before reconnect".to_string(),
        };
        let timed_out = PushGenerationBarrierFailure {
            before: 1,
            saw_not_connected: true,
            reconnect_enqueued: true,
            reason: "generation transition timed out".to_string(),
        };

        assert!(!terminal.can_quarantine());
        assert!(timed_out.can_quarantine());
    }

    #[tokio::test]
    async fn push_reconnect_barrier_awaits_new_publisher_generation_and_quarantine_tracks_push() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;
        use std::sync::atomic::AtomicUsize;

        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let accepts = Arc::new(AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();

        std::thread::spawn(move || {
            while let Ok((mut stream, _)) = listener.accept() {
                let conn_no = accepts_srv.fetch_add(1, Ordering::AcqRel) + 1;
                std::thread::spawn(move || {
                    let _ = stream.write_all(
                        b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
                    );
                    let _ = stream.flush();
                    let mut reader = BufReader::new(stream.try_clone().expect("clone"));
                    let mut line = String::new();
                    while reader.read_line(&mut line).unwrap_or(0) > 0 {
                        if line.trim().starts_with("PING") {
                            let _ = stream.write_all(b"PONG\r\n");
                            let _ = stream.flush();
                        }
                        line.clear();
                    }
                });
                if conn_no >= 3 && stop_rx.try_recv().is_ok() {
                    break;
                }
            }
        });

        let push = PushClient::connect(
            PushClientOptions::from_publisher_configs(
                "flow-test-barrier",
                vec![jetstream_push::PublisherConfig::plain(addr)],
            )
            .unwrap(),
        )
        .await
        .expect("connect");
        assert_eq!(push.connection_generation(), (1, true));
        assert_eq!(accepts.load(Ordering::Acquire), 1);

        let mut quarantine = PublishQuarantine {
            generation: 1,
            saw_not_connected: false,
            items: VecDeque::new(),
        };
        assert!(!quarantine.observes_new_generation(None));
        assert!(quarantine.saw_not_connected);
        assert!(!quarantine.observes_new_generation(Some(&push)));

        force_reconnect_and_await_push_generation(&push, Duration::from_secs(3))
            .await
            .expect("push reconnect barrier");

        assert!(accepts.load(Ordering::Acquire) >= 2);
        assert_eq!(push.connection_generation(), (2, true));
        assert!(quarantine.observes_new_generation(Some(&push)));
        drop(stop_tx);
    }

    #[tokio::test]
    async fn pending_cmd_expires_promptly_when_active_drains_after_queue_full() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (_stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let _ = stream.write_all(
                    b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
                );
                let _ = stream.flush();
                let mut reader = BufReader::new(stream.try_clone().expect("clone"));
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    if line.trim().starts_with("PING") {
                        let _ = stream.write_all(b"PONG\r\n");
                        let _ = stream.flush();
                        break;
                    }
                    line.clear();
                }
                let _ = stop_rx.recv();
            }
        });

        let mut cfg = jetstream_push::PublisherConfig::plain(addr);
        cfg.max_in_flight = 64;
        cfg.write_buf_capacity = 512;
        cfg.ack_timeout = Duration::from_secs(10);

        let push = PushClient::connect(
            PushClientOptions::from_publisher_configs("flow-test-stalled", vec![cfg]).unwrap(),
        )
        .await
        .expect("connect stalled server");

        let large = bytes::Bytes::from(vec![b'x'; 256 * 1024]);
        let mut handles = Vec::new();
        for i in 0..32u32 {
            let p = push.clone();
            let payload = large.clone();
            handles.push(tokio::spawn(async move {
                let id = format!("msg-{i:04}");
                p.publish(
                    b"flows.raw.test",
                    b"events",
                    None,
                    id.as_bytes(),
                    &[],
                    payload,
                    Duration::from_millis(80 + u64::from(i) * 5),
                )
                .await
            }));
        }

        let results = tokio::time::timeout(Duration::from_secs(3), async {
            let mut out = Vec::with_capacity(handles.len());
            for h in handles {
                out.push(h.await.expect("join"));
            }
            out
        })
        .await
        .expect("pending_cmd stalled past 3s instead of timing out promptly");

        assert!(
            results
                .iter()
                .all(|r| matches!(r, Err(err) if err.kind == PushErrorKind::Timeout)),
            "expected all stalled publishes to fail with Timeout, got {results:?}"
        );
    }

    #[test]
    fn ownership_inventory_round_trip() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!("ownership-inv-{nanos}.json"));
        let inv = OwnershipInventory {
            stream: "flows".to_string(),
            subjects: vec![
                DETACHED_SENTINEL_SUBJECT.to_string(),
                "flows.raw.netflow".to_string(),
                "flows.raw.ipfix".to_string(),
            ],
        };
        write_ownership_inventory(&path, &inv).unwrap();
        let loaded = load_ownership_inventory(&path).unwrap().expect("present");
        assert_eq!(loaded.stream, "flows");
        assert!(loaded.subjects.iter().any(|s| s == "flows.raw.ipfix"));
        assert!(
            !loaded
                .subjects
                .iter()
                .any(|s| s == DETACHED_SENTINEL_SUBJECT)
        );
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn rollback_forward_rollback_never_restores_detached_sentinel() {
        let required = vec!["flows.raw.netflow".to_string()];
        let first_inventory = OwnershipInventory {
            stream: "flows".to_string(),
            subjects: required.clone(),
        };
        let first_restore = rollback_restore_subjects(&required, &[], Some(&first_inventory));
        assert_eq!(first_restore, required);

        // First rollback leaves the plumbing sentinel on the empty `flows`
        // stream. A subsequent forward ensure reports sentinel + real subject.
        let verified_after_forward = vec![
            DETACHED_SENTINEL_SUBJECT.to_string(),
            "flows.raw.netflow".to_string(),
        ];
        let second_inventory = OwnershipInventory {
            stream: "flows".to_string(),
            subjects: durable_owned_subjects(verified_after_forward),
        };

        let second_restore = rollback_restore_subjects(&required, &[], Some(&second_inventory));
        assert_eq!(second_restore, vec!["flows.raw.netflow".to_string()]);
        let sources = rollback_detach_sources(None, Some(&second_inventory));
        assert_eq!(
            sources,
            vec![("flows".to_string(), vec!["flows.raw.netflow".to_string()])]
        );
    }

    #[test]
    fn rollback_uses_forward_marker_target_when_inventory_is_stale() {
        let marker = RehomeMarker {
            target_stream: "flows".to_string(),
            subjects: vec!["flows.raw.ipfix".to_string()],
        };
        let stale_inventory = OwnershipInventory {
            stream: "events".to_string(),
            subjects: vec!["flows.raw.netflow".to_string()],
        };
        assert_eq!(
            rollback_detach_sources(Some(&marker), Some(&stale_inventory)),
            vec![("flows".to_string(), vec!["flows.raw.ipfix".to_string()])]
        );
    }

    #[test]
    fn never_attempted_not_expired_by_short_attempt_horizon() {
        let item = PendingPublish::new("flows.raw.netflow".into(), vec![1, 2, 3]);
        // 90s attempt horizon must not drop a never-attempted message immediately.
        assert!(!past_retry_horizon(&item, Duration::from_secs(90)));
        let attempted = item.mark_attempted_at(Instant::now());
        assert!(!past_retry_horizon(&attempted, Duration::from_secs(90)));
        // Zero window: after attempt, immediately past horizon.
        assert!(past_retry_horizon(&attempted, Duration::ZERO));
    }

    #[test]
    fn restore_normalize_drops_exacts_under_wildcard() {
        let normalized = normalize_stream_subjects(vec![
            "flows.raw.>".to_string(),
            "flows.raw.netflow".to_string(),
            "flows.raw.sflow".to_string(),
        ]);
        assert_eq!(normalized, vec!["flows.raw.>".to_string()]);
    }

    #[test]
    fn wildcard_star_does_not_cover_gt() {
        assert!(!subject_covers("flows.raw.*", "flows.raw.>"));
        assert!(subject_covers("flows.raw.>", "flows.raw.*"));
        let normalized =
            normalize_stream_subjects(vec!["flows.raw.*".to_string(), "flows.raw.>".to_string()]);
        assert_eq!(normalized, vec!["flows.raw.>".to_string()]);
    }

    const GIB: i64 = 1024 * 1024 * 1024;

    fn flows_shape(max_bytes: i64, replicas: usize) -> FlowsStreamShape {
        FlowsStreamShape {
            max_bytes,
            max_age: Duration::from_secs(6 * 60 * 60),
            replicas,
        }
    }

    /// An existing `flows` stream as the server reports it: discard-old buffer,
    /// the given size and replicas, and the given owner claim (`None` = legacy).
    fn existing_flows(
        subjects: &[&str],
        max_bytes: i64,
        replicas: usize,
        owner: Option<&str>,
    ) -> jetstream::stream::Config {
        let mut config = jetstream::stream::Config {
            name: "flows".to_string(),
            subjects: subjects.iter().map(|s| (*s).to_string()).collect(),
            storage: StorageType::File,
            retention: RetentionPolicy::Limits,
            discard: DiscardPolicy::Old,
            max_bytes,
            max_age: Duration::from_secs(6 * 60 * 60),
            num_replicas: replicas,
            duplicate_window: Duration::from_secs(PREFERRED_DUPLICATE_WINDOW_SECS),
            ..Default::default()
        };
        if let Some(owner) = owner {
            config
                .metadata
                .insert(STREAM_OWNER_METADATA_KEY.to_string(), owner.to_string());
        }
        config
    }

    fn netflow_subjects() -> Vec<String> {
        vec!["flows.raw.netflow".to_string()]
    }

    #[test]
    fn full_flows_stream_reconciles_down_to_configured_size() {
        // 10 GiB stream, full, claimed by an earlier flow-collector; profile says 8 GiB.
        let existing = existing_flows(&["flows.raw.netflow"], 10 * GIB, 3, Some("flow-collector"));
        let plan = reconcile_existing_flows_stream(
            &existing,
            (10 * GIB) as u64,
            &netflow_subjects(),
            flows_shape(8 * GIB, 3),
        );

        // Discard-old: reconcile below the stored bytes; JetStream evicts oldest.
        assert!(plan.needs_update);
        assert_eq!(plan.config.max_bytes, 8 * GIB);
        assert_eq!(plan.config.discard, DiscardPolicy::Old);
        assert_eq!(
            plan.max_bytes,
            Some(LimitChange {
                before: 10 * GIB,
                after: 8 * GIB
            })
        );
        assert!(plan.evicts_oldest());
        assert_eq!(stream_owner(&plan.config), Some(FLOW_COLLECTOR_OWNER));

        let line = plan
            .shape_log_line("flows")
            .expect("before/after is logged");
        assert!(line.contains("stored_bytes=10737418240"), "{line}");
        assert!(
            line.contains("max_bytes 10737418240 -> 8589934592"),
            "{line}"
        );
        assert!(line.contains("evicts the oldest"), "{line}");
    }

    #[test]
    fn reconcile_sets_max_age_and_replicas_with_before_after() {
        let mut existing =
            existing_flows(&["flows.raw.netflow"], 8 * GIB, 1, Some("flow-collector"));
        existing.max_age = Duration::from_secs(24 * 60 * 60);
        let plan = reconcile_existing_flows_stream(
            &existing,
            GIB as u64,
            &netflow_subjects(),
            flows_shape(8 * GIB, 3),
        );
        assert_eq!(plan.config.num_replicas, 3);
        assert_eq!(plan.config.max_age, Duration::from_secs(6 * 60 * 60));
        assert_eq!(
            plan.replicas,
            Some(LimitChange {
                before: 1,
                after: 3
            })
        );
        assert!(plan.max_bytes.is_none());
        assert!(!plan.evicts_oldest());
        let line = plan.shape_log_line("flows").unwrap();
        assert!(line.contains("stored_bytes=1073741824"), "{line}");
        assert!(line.contains("num_replicas 1 -> 3"), "{line}");
        assert!(line.contains("max_age 86400s -> 21600s"), "{line}");
    }

    #[test]
    fn claim_overrides_event_writer_claim() {
        // EventWriter created flows as its 1 GiB R1 fallback and claimed it.
        let existing = existing_flows(&["flows.raw.netflow"], GIB, 1, Some("event-writer"));
        let plan = reconcile_existing_flows_stream(
            &existing,
            (GIB / 2) as u64,
            &netflow_subjects(),
            flows_shape(8 * GIB, 3),
        );
        assert!(plan.needs_update);
        assert!(plan.claims());
        assert_eq!(plan.previous_owner.as_deref(), Some("event-writer"));
        assert_eq!(stream_owner(&plan.config), Some(FLOW_COLLECTOR_OWNER));
        assert_eq!(plan.config.max_bytes, 8 * GIB);
        assert_eq!(plan.config.num_replicas, 3);
        let line = plan.ownership_log_line("flows").unwrap();
        assert!(
            line.contains("'event-writer' -> 'flow-collector'"),
            "{line}"
        );

        // Once claimed and reconciled, the next start changes nothing.
        let again = reconcile_existing_flows_stream(
            &plan.config,
            (GIB / 2) as u64,
            &netflow_subjects(),
            flows_shape(8 * GIB, 3),
        );
        assert!(!again.needs_update);
        assert!(!again.claims());
        assert!(again.ownership_log_line("flows").is_none());
        assert!(again.shape_log_line("flows").is_none());
    }

    #[test]
    fn claims_legacy_stream_without_metadata() {
        // Created before ownership claims existed: no metadata at all.
        let existing = existing_flows(&["flows.raw.netflow"], 10 * GIB, 1, None);
        assert!(existing.metadata.is_empty());
        let plan = reconcile_existing_flows_stream(
            &existing,
            (9 * GIB) as u64,
            &netflow_subjects(),
            flows_shape(8 * GIB, 3),
        );
        assert!(plan.needs_update);
        assert_eq!(plan.previous_owner, None);
        assert_eq!(stream_owner(&plan.config), Some(FLOW_COLLECTOR_OWNER));
        assert_eq!(plan.config.max_bytes, 8 * GIB);
        assert!(plan.evicts_oldest());
        let line = plan.ownership_log_line("flows").unwrap();
        assert!(line.contains("none (legacy stream)"), "{line}");
    }

    #[test]
    fn claim_keeps_subjects_and_other_metadata() {
        // Extension subject added by another writer, plus an unrelated metadata key.
        let mut existing = existing_flows(
            &["flows.raw.netflow", "flows.raw.ipfix"],
            GIB,
            1,
            Some("event-writer"),
        );
        existing
            .metadata
            .insert("example.note".to_string(), "kept".to_string());
        let plan = reconcile_existing_flows_stream(
            &existing,
            0,
            &[
                "flows.raw.netflow".to_string(),
                "flows.raw.sflow".to_string(),
            ],
            flows_shape(8 * GIB, 1),
        );
        assert_eq!(stream_owner(&plan.config), Some(FLOW_COLLECTOR_OWNER));
        assert_eq!(
            plan.config.metadata.get("example.note").map(String::as_str),
            Some("kept")
        );
        for subject in ["flows.raw.netflow", "flows.raw.ipfix", "flows.raw.sflow"] {
            assert!(
                plan.config.subjects.iter().any(|s| s == subject),
                "subject {subject} must survive the reconcile: {:?}",
                plan.config.subjects
            );
        }
    }

    #[test]
    fn created_flows_stream_carries_claim() {
        let config = new_flows_stream_config("flows", &netflow_subjects(), flows_shape(8 * GIB, 3));
        assert_eq!(stream_owner(&config), Some(FLOW_COLLECTOR_OWNER));
        assert_eq!(config.max_bytes, 8 * GIB);
        assert_eq!(config.num_replicas, 3);
        assert_eq!(config.discard, DiscardPolicy::Old);
    }

    #[test]
    fn owner_claim_serializes_as_stream_metadata() {
        // The claim must reach the wire as JetStream `metadata`, which EventWriter reads.
        let config = new_flows_stream_config("flows", &netflow_subjects(), flows_shape(GIB, 1));
        let json = serde_json::to_value(&config).unwrap();
        assert_eq!(json["metadata"]["serviceradar.owner"], "flow-collector");
    }

    #[test]
    fn flow_batcher_groups_raw_subjects_and_keeps_host_slice_solo() {
        let t0 = Instant::now();
        let t1 = t0 + Duration::from_millis(5);
        let mut batcher = FlowBatcher::default();
        let mut out = Vec::new();

        // Host-slice traffic stays single-message without batch header.
        batcher.push(
            (Arc::from("flow.host-slice.agent-1"), vec![1, 2, 3], t0),
            3,
            &mut out,
        );
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].subject.as_ref(), "flow.host-slice.agent-1");
        assert_eq!(out[0].content_type, None);
        assert_eq!(out[0].flow_count, 1);
        assert_eq!(out[0].payload.as_ref(), &[1, 2, 3]);
        out.clear();

        // Three raw flows on the same subject seal at max_flows=3 with earliest ingress time.
        batcher.push(
            (Arc::from("flows.raw.netflow"), vec![0x10, 0x11], t1),
            3,
            &mut out,
        );
        batcher.push(
            (Arc::from("flows.raw.netflow"), vec![0x20], t0),
            3,
            &mut out,
        );
        batcher.push((Arc::from("flows.raw.sflow"), vec![0x30], t1), 3, &mut out);
        assert!(out.is_empty());

        batcher.push(
            (Arc::from("flows.raw.netflow"), vec![0x40, 0x41, 0x42], t1),
            3,
            &mut out,
        );
        assert_eq!(out.len(), 1);
        let sealed = &out[0];
        assert_eq!(sealed.subject.as_ref(), "flows.raw.netflow");
        assert_eq!(sealed.content_type, Some(FLOW_BATCH_CONTENT_TYPE));
        assert_eq!(sealed.flow_count, 3);
        assert_eq!(sealed.ingress_at, t0);
        assert_eq!(
            sealed.payload.as_ref(),
            &[
                0x0a, 2, 0x10, 0x11, 0x0a, 1, 0x20, 0x0a, 3, 0x40, 0x41, 0x42
            ]
        );
        assert!(sealed.msg_id.starts_with("fcb-"));
        out.clear();

        // Remaining sflow partial batch flushes cleanly via flush_due.
        batcher.flush_due(
            t1 + FLOW_BATCH_FLUSH_INTERVAL + Duration::from_secs(1),
            &mut out,
        );
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].subject.as_ref(), "flows.raw.sflow");
        assert_eq!(out[0].flow_count, 1);
        assert_eq!(out[0].content_type, Some(FLOW_BATCH_CONTENT_TYPE));
        assert_eq!(out[0].payload.as_ref(), &[0x0a, 1, 0x30]);
        out.clear();

        // Single flow exceeding MAX_FLOW_BATCH_BYTES bypasses batching.
        batcher.push(
            (
                Arc::from("flows.raw.netflow"),
                vec![0xaa; MAX_FLOW_BATCH_BYTES + 1],
                t0,
            ),
            10,
            &mut out,
        );
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].content_type, None);
        assert_eq!(out[0].flow_count, 1);
        out.clear();

        // Distinct batches on the same subject get distinct msg_ids even for identical bytes.
        let mut a = Vec::new();
        let mut b = Vec::new();
        batcher.push((Arc::from("flows.raw.netflow"), vec![7, 8], t0), 2, &mut a);
        batcher.push((Arc::from("flows.raw.netflow"), vec![7, 8], t0), 2, &mut a);
        batcher.push((Arc::from("flows.raw.netflow"), vec![7, 8], t0), 2, &mut b);
        batcher.push((Arc::from("flows.raw.netflow"), vec![7, 8], t0), 2, &mut b);
        assert_eq!(a[0].payload, b[0].payload);
        assert_ne!(a[0].msg_id, b[0].msg_id);
    }
}

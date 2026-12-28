//! A Flowgger output that publishes every log record to a NATS JetStream subject.
//! Enable with `--features nats-output`.

use {
    super::Output,
    crate::flowgger::normalized::{
        self,
        batch::{Batch, Batcher, Limits},
    },
    crate::flowgger::{config::Config, merger::Merger},
    async_nats::jetstream::{
        context::{ContextBuilder, PublishAckFuture, PublishError, PublishErrorKind},
        message::PublishMessage,
    },
    async_nats::{Client, ConnectOptions, jetstream},
    serviceradar_cert_policy::nats_stream_limit::{self, StreamSetup},
    std::{
        any::Any,
        cmp::{max, min},
        panic::{AssertUnwindSafe, catch_unwind},
        path::PathBuf,
        sync::{Arc, Mutex, mpsc::Receiver},
        thread,
        time::{Duration, Instant},
    },
    tokio::{
        runtime::Builder as RtBuilder,
        sync::{Mutex as AsyncMutex, mpsc},
        task::JoinSet,
        time::{sleep, timeout},
    },
};

fn next_backoff(current: Duration, maximum: Duration) -> Duration {
    min(current.checked_mul(2).unwrap_or(maximum), maximum)
}

const MAX_ACK_RETRY_HORIZON: Duration = Duration::from_secs(90);

fn ack_retry_horizon(duplicate_window: Duration, publish_timeout: Duration) -> Option<Duration> {
    // Keep one full publish timeout between the last retry and expiration of
    // JetStream's duplicate window. This gives a retry already accepted by the
    // client time to reach the server before its message ID stops being safe.
    // Cap the horizon so an unusually large server window cannot head-of-line
    // block fresh syslog records for an operationally unbounded period.
    let safety_margin = max(publish_timeout, Duration::from_millis(1));
    duplicate_window
        .checked_sub(safety_margin)
        .map(|horizon| min(horizon, MAX_ACK_RETRY_HORIZON))
        .filter(|horizon| !horizon.is_zero())
}

fn ack_retry_deadline(
    possible_store_started: Instant,
    duplicate_window: Duration,
    publish_timeout: Duration,
) -> Option<Instant> {
    possible_store_started.checked_add(ack_retry_horizon(duplicate_window, publish_timeout)?)
}

fn remaining_retry_budget(deadline: Instant, now: Instant) -> Option<Duration> {
    deadline
        .checked_duration_since(now)
        .filter(|remaining| !remaining.is_zero())
}

fn retry_delay(backoff: Duration, remaining: Duration) -> Option<Duration> {
    (backoff < remaining).then_some(backoff)
}

fn new_message_id() -> String {
    format!("flowgger-{:032x}", rand::random::<u128>())
}

fn permanent_publish_error(kind: PublishErrorKind) -> bool {
    matches!(
        kind,
        PublishErrorKind::MaxPayloadExceeded
            | PublishErrorKind::WrongLastMessageId
            | PublishErrorKind::WrongLastSequence
    )
}

#[derive(Clone, Copy, Debug)]
enum PublishStage {
    Send,
    Acknowledgment,
}

impl std::fmt::Display for PublishStage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Send => f.write_str("send"),
            Self::Acknowledgment => f.write_str("acknowledgment"),
        }
    }
}

#[derive(Debug)]
struct PublishFailure {
    stage: PublishStage,
    error: PublishError,
    possible_store_started: Option<Instant>,
}

struct NATSConnection {
    cert_policy: Option<serviceradar_cert_policy::nats::Guard>,
    client: Client,
    js: jetstream::Context,
    duplicate_window: Duration,
}

fn panic_message(payload: &Box<dyn Any + Send>) -> String {
    if let Some(message) = payload.downcast_ref::<&str>() {
        (*message).to_string()
    } else if let Some(message) = payload.downcast_ref::<String>() {
        message.clone()
    } else {
        "non-string panic payload".to_string()
    }
}

fn receive_records(
    arx: Arc<Mutex<Receiver<Vec<u8>>>>,
) -> Result<mpsc::Receiver<Result<Vec<u8>, String>>, String> {
    let (tx, rx) = mpsc::channel(1);
    thread::Builder::new()
        .name("flowgger-nats-queue".into())
        .spawn(move || {
            loop {
                let record = match arx.lock() {
                    Ok(receiver) => match receiver.recv() {
                        Ok(bytes) => Ok(bytes),
                        Err(_) => break,
                    },
                    Err(_) => {
                        let _ = tx.blocking_send(Err(
                            "Flowgger NATS output queue mutex is poisoned".into(),
                        ));
                        break;
                    }
                };
                // Release the shared receiver lock before applying backpressure so
                // other configured NATS workers can continue receiving records.
                if tx.blocking_send(record).is_err() {
                    break;
                }
            }
        })
        .map_err(|error| format!("Failed to start Flowgger NATS queue bridge: {error}"))?;
    Ok(rx)
}

fn positive_size(cfg: &Config, key: &str, default: usize) -> usize {
    match cfg.lookup(key) {
        None => default,
        Some(value) => match value.as_integer().and_then(|n| usize::try_from(n).ok()) {
            Some(n) if n > 0 => n,
            _ => panic!("{key} must be a positive integer"),
        },
    }
}

mod config;
mod publisher;
use config::NATSConfig;
pub use config::NATSOutput;
use publisher::NATSPublisher;

struct NATSWorker {
    arx: Arc<Mutex<Receiver<Vec<u8>>>>,
    cfg: NATSConfig,
}

impl NATSWorker {
    async fn run(self) -> Result<(), String> {
        let publisher = Arc::new(NATSPublisher {
            cfg: self.cfg.clone(),
        });
        let connection = Arc::new(AsyncMutex::new(Arc::new(
            publisher
                .connect_with_retry()
                .await
                .map_err(|err| format!("NATS initial connection failed: {err}"))?,
        )));
        let mut records = receive_records(Arc::clone(&self.arx))?;
        let mut pending = JoinSet::new();
        let mut pending_bytes = 0usize;
        let mut staged: Option<Batch> = None;
        let mut batcher = Batcher::new(self.cfg.limits);
        let mut closed = false;
        // The first fatal error, and when to stop waiting for the records
        // already admitted. Nothing more is admitted once it is set.
        let mut fatal: Option<(String, tokio::time::Instant)> = None;

        loop {
            if let Some(message) = staged.as_ref()
                && pending.len() < self.cfg.max_inflight
                && message.payload.len() <= self.cfg.max_inflight_bytes - pending_bytes
            {
                let Batch {
                    payload, ruleset, ..
                } = staged.take().unwrap();
                let (schema, schema_value) = normalized::SCHEMA_HEADER;
                let payload_size = payload.len();
                let message_id = new_message_id();
                let mut publish = PublishMessage::build()
                    .payload(payload.into())
                    .header("Content-Type", "application/x-protobuf")
                    .header(schema, schema_value)
                    .message_id(&message_id);
                if !ruleset.is_empty() {
                    publish = publish.header(normalized::RULESET_HEADER, ruleset.as_str());
                }
                let publisher = Arc::clone(&publisher);
                let connection = Arc::clone(&connection);
                pending_bytes += payload_size;
                pending.spawn(async move {
                    let result = publisher
                        .publish_with_retry(
                            &connection,
                            &publisher.cfg.subject,
                            publish,
                            &message_id,
                            payload_size,
                        )
                        .await;
                    (payload_size, result)
                });
                continue;
            }
            // The source has closed or the output is failing, so no record
            // will complete the open batch.
            if (closed || fatal.is_some())
                && staged.is_none()
                && let Some(batch) = batcher.flush()
            {
                staged = Some(batch);
                continue;
            }
            if staged.is_none() && pending.is_empty() && (closed || fatal.is_some()) {
                let current = connection.lock().await.clone();
                publisher.flush_on_close(&current).await;
                return match fatal {
                    Some((error, _)) => Err(error),
                    None => Ok(()),
                };
            }
            let drain_deadline = fatal.as_ref().map(|(_, deadline)| *deadline);
            let batch_deadline = batcher.deadline();
            let mut failure = None;
            tokio::select! {
                // Surface failures before accepting more records when both are
                // ready. Completed tasks still occupy their admission slots.
                biased;
                completion = pending.join_next(), if !pending.is_empty() => {
                    let (size, result) = completion.unwrap()
                        .map_err(|err| format!("Flowgger NATS publish task failed: {err}"))?;
                    pending_bytes -= size;
                    failure = result.err();
                }
                // select! evaluates this expression even when the branch is disabled.
                _ = tokio::time::sleep_until(drain_deadline.unwrap_or_else(tokio::time::Instant::now)), if drain_deadline.is_some() => {
                    let (error, _) = fatal.take().unwrap();
                    return Err(format!(
                        "{error}; abandoned {} pending and {} staged NATS records after waiting {:?} for their acknowledgments",
                        pending.len(), usize::from(staged.is_some()), self.cfg.timeout,
                    ));
                }
                // The oldest record of the open batch has waited long enough.
                _ = tokio::time::sleep_until(batch_deadline.unwrap_or_else(tokio::time::Instant::now)), if batch_deadline.is_some() && fatal.is_none() && staged.is_none() => {
                    staged = batcher.flush();
                }
                record = records.recv(), if fatal.is_none() && !closed && staged.is_none() && pending.len() < self.cfg.max_inflight => {
                    match record {
                        Some(Ok(bytes)) => match batcher.push_bounded(&bytes, tokio::time::Instant::now(),self.cfg.max_inflight_bytes) {
                            Ok(message) => staged = message,
                            Err(error) => failure = Some(error),
                        },
                        Some(Err(err)) => failure = Some(err),
                        None => closed = true,
                    }
                }
            }
            match (failure, &fatal) {
                // The output still fails. Records already admitted get one
                // publish timeout to be acknowledged first, so the exit is
                // bounded even when reconnects are unlimited.
                (Some(error), None) => {
                    fatal = Some((error, tokio::time::Instant::now() + self.cfg.timeout));
                }
                (Some(error), Some(_)) => {
                    eprintln!("NATS publish failed while the output was already failing: {error}");
                }
                (None, _) => {}
            }
        }
    }
}

impl Output for NATSOutput {
    fn start(&self, arx: Arc<Mutex<Receiver<Vec<u8>>>>, _merger: Option<Box<dyn Merger>>) {
        for _ in 0..self.workers {
            let arx = Arc::clone(&arx);
            let cfg = self.cfg.clone();

            thread::spawn(move || {
                let result = catch_unwind(AssertUnwindSafe(|| -> Result<(), String> {
                    let rt = RtBuilder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|err| {
                            format!("Failed to create Flowgger NATS Tokio runtime: {err}")
                        })?;

                    rt.block_on(async { NATSWorker { arx, cfg }.run().await })
                }));

                match result {
                    Ok(Ok(())) => {}
                    Ok(Err(err)) => {
                        eprintln!("Flowgger NATS output worker failed: {err}");
                        std::process::exit(1);
                    }
                    Err(payload) => {
                        eprintln!(
                            "Flowgger NATS output worker panicked: {}",
                            panic_message(&payload)
                        );
                        std::process::exit(1);
                    }
                }
            });
        }
    }
}

#[cfg(all(test, feature = "nats-output"))]
#[path = "nats_output_integration_tests.rs"]
mod integration_tests;

#[cfg(all(test, feature = "nats-output"))]
mod tests;

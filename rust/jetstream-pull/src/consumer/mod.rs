//! Bind-only JetStream pull consumer, byte-budgeted pull capacity accounting,
//! partial-pull settlement (#7812), and in-flight `+WPI` tracking (D4, D11).

mod session;

use async_nats::Client;
use async_nats::jetstream::consumer::{self, PullConsumer, pull};
use async_nats::jetstream::context::{
    ConsumerInfoError, ConsumerInfoErrorKind, GetStreamErrorKind,
};
use async_nats::jetstream::{Context, ErrorCode, Message};
use tokio::sync::watch;
use tracing::{debug, warn};

pub use self::session::PullSession;
use crate::ack::AckHandle;
pub use crate::capacity::{
    ActivePull, InFlightEntry, InFlightTracker, PullCapacity, PullSettlement, PullSettlementReason,
};
use crate::config::PullConfig;
use crate::{PullError, Result};

/// Current binding state of a [`BindOnlyConsumer`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConsumerState {
    Unbound,
    Bound,
}

/// A message returned by [`PullSession`] paired with its move-only [`AckHandle`].
pub struct PulledMessage {
    pub message: Message,
    pub handle: AckHandle,
    pub byte_len: usize,
}

/// Bind-only JetStream pull consumer wrapper.
///
/// ONLY calls `get_stream` and `get_consumer`. Never creates, updates, or
/// deletes streams or durables (design D4).
pub struct BindOnlyConsumer {
    js: Context,
    client: Client,
    stream_name: String,
    consumer_name: String,
    config: PullConfig,
    state: ConsumerState,
    bound: Option<PullConsumer>,
}

impl BindOnlyConsumer {
    /// Creates a new unbound handle for an externally managed stream/durable.
    pub fn new(
        js: Context,
        stream_name: impl Into<String>,
        consumer_name: impl Into<String>,
        config: PullConfig,
    ) -> Result<Self> {
        config.validate()?;
        let stream_name = stream_name.into();
        let consumer_name = consumer_name.into();
        if stream_name.is_empty() {
            return Err(PullError::InvalidConfig(
                "stream_name must not be empty".to_string(),
            ));
        }
        if consumer_name.is_empty() {
            return Err(PullError::InvalidConfig(
                "consumer_name must not be empty".to_string(),
            ));
        }
        let client = js.client();
        Ok(Self {
            js,
            client,
            stream_name,
            consumer_name,
            config,
            state: ConsumerState::Unbound,
            bound: None,
        })
    }

    /// Returns whether the consumer is currently bound.
    pub fn state(&self) -> ConsumerState {
        self.state
    }

    /// Target stream name.
    pub fn stream_name(&self) -> &str {
        &self.stream_name
    }

    /// Target durable/consumer name.
    pub fn consumer_name(&self) -> &str {
        &self.consumer_name
    }

    /// Pull configuration for this consumer.
    pub fn config(&self) -> &PullConfig {
        &self.config
    }

    /// Cached consumer info if currently bound.
    pub fn consumer_info(&self) -> Option<&consumer::Info> {
        self.bound.as_ref().map(PullConsumer::cached_info)
    }

    /// Transitions the handle back to [`ConsumerState::Unbound`] (e.g., after a
    /// `ConsumerDeleted` error).
    pub fn mark_unbound(&mut self) {
        self.state = ConsumerState::Unbound;
        self.bound = None;
    }

    /// Attempts a single bind-only lookup via `get_stream` + `get_consumer`.
    ///
    /// Returns `Ok(true)` when bound, `Ok(false)` when the stream or consumer
    /// does not yet exist, and `Err(...)` for non-missing errors (e.g.
    /// push-based consumer or permission/transport failures).
    pub async fn try_bind_once(&mut self) -> Result<bool> {
        let stream = match self.js.get_stream(&self.stream_name).await {
            Ok(stream) => stream,
            Err(err) => {
                if is_stream_missing(&err) {
                    debug!(
                        stream = %self.stream_name,
                        consumer = %self.consumer_name,
                        "stream not found during bind-only attempt"
                    );
                    self.mark_unbound();
                    return Ok(false);
                }
                self.mark_unbound();
                return Err(PullError::StreamBind {
                    stream: self.stream_name.clone(),
                    message: err.to_string(),
                });
            }
        };

        let consumer: PullConsumer = match stream
            .get_consumer::<pull::Config>(&self.consumer_name)
            .await
        {
            Ok(consumer) => consumer,
            Err(err) => {
                if is_consumer_missing(err.as_ref()) {
                    debug!(
                        stream = %self.stream_name,
                        consumer = %self.consumer_name,
                        "consumer not found during bind-only attempt"
                    );
                    self.mark_unbound();
                    return Ok(false);
                }
                let message = err.to_string();
                self.mark_unbound();
                if message.contains("delivery subject") {
                    return Err(PullError::ConsumerPushBased {
                        stream: self.stream_name.clone(),
                        consumer: self.consumer_name.clone(),
                    });
                }
                return Err(PullError::ConsumerBind {
                    stream: self.stream_name.clone(),
                    consumer: self.consumer_name.clone(),
                    message,
                });
            }
        };

        debug!(
            stream = %self.stream_name,
            consumer = %self.consumer_name,
            ack_policy = ?consumer.cached_info().config.ack_policy,
            "bound to existing pull consumer"
        );
        self.bound = Some(consumer);
        self.state = ConsumerState::Bound;
        Ok(true)
    }

    /// Retries binding with capped exponential backoff until the stream and
    /// durable exist.
    pub async fn bind_with_retry(&mut self) -> Result<&PullConsumer> {
        let mut backoff = self.config.bind_retry_initial;
        loop {
            match self.try_bind_once().await {
                Ok(true) => {
                    return Ok(self
                        .bound
                        .as_ref()
                        .expect("bound consumer must be present after Ok(true)"));
                }
                Ok(false) => {
                    tokio::time::sleep(backoff).await;
                    backoff = self.config.next_bind_backoff(backoff);
                }
                Err(err @ PullError::ConsumerPushBased { .. }) => return Err(err),
                Err(err) => {
                    warn!(
                        stream = %self.stream_name,
                        consumer = %self.consumer_name,
                        error = %err,
                        retry_in = ?backoff,
                        "bind-only attempt failed; retrying"
                    );
                    tokio::time::sleep(backoff).await;
                    backoff = self.config.next_bind_backoff(backoff);
                }
            }
        }
    }

    /// Same as [`Self::bind_with_retry`], aborting with [`PullError::Shutdown`]
    /// if the shutdown watch transitions to `true`.
    pub async fn bind_with_retry_until(
        &mut self,
        mut shutdown: watch::Receiver<bool>,
    ) -> Result<&PullConsumer> {
        let mut backoff = self.config.bind_retry_initial;
        loop {
            if *shutdown.borrow() {
                return Err(PullError::Shutdown);
            }
            match self.try_bind_once().await {
                Ok(true) => {
                    return Ok(self
                        .bound
                        .as_ref()
                        .expect("bound consumer must be present after Ok(true)"));
                }
                Ok(false) => {}
                Err(err @ PullError::ConsumerPushBased { .. }) => return Err(err),
                Err(err) => {
                    warn!(
                        stream = %self.stream_name,
                        consumer = %self.consumer_name,
                        error = %err,
                        retry_in = ?backoff,
                        "bind-only attempt failed; retrying"
                    );
                }
            }
            tokio::select! {
                _ = tokio::time::sleep(backoff) => {
                    backoff = self.config.next_bind_backoff(backoff);
                }
                changed = shutdown.changed() => {
                    if changed.is_err() || *shutdown.borrow() {
                        return Err(PullError::Shutdown);
                    }
                }
            }
        }
    }

    /// Starts a [`PullSession`] from the currently bound consumer.
    ///
    /// Pass `ordered_single_worker = true` only when this single worker
    /// exclusively owns the durable (e.g., a block-leased ordered stream) so
    /// [`AckBatcher`] may safely collapse contiguous `+ACK`s on `AckPolicy::All`.
    pub fn start_session(&self, ordered_single_worker: bool) -> Result<PullSession> {
        let consumer = self.bound.clone().ok_or_else(|| PullError::ConsumerBind {
            stream: self.stream_name.clone(),
            consumer: self.consumer_name.clone(),
            message: "consumer is not bound".to_string(),
        })?;
        Ok(PullSession::new(
            consumer,
            self.js.clone(),
            self.client.clone(),
            self.config.clone(),
            ordered_single_worker,
        ))
    }

    /// Binds with retry and immediately starts a [`PullSession`].
    pub async fn into_session_with_retry(
        mut self,
        ordered_single_worker: bool,
    ) -> Result<PullSession> {
        self.bind_with_retry().await?;
        self.start_session(ordered_single_worker)
    }
}

fn is_stream_missing(err: &async_nats::jetstream::context::GetStreamError) -> bool {
    match err.kind() {
        GetStreamErrorKind::JetStream(js_err) => {
            js_err.error_code() == ErrorCode::STREAM_NOT_FOUND || js_err.code() == 404
        }
        _ => false,
    }
}

fn is_consumer_missing(err: &(dyn std::error::Error + 'static)) -> bool {
    if let Some(info_err) = err.downcast_ref::<ConsumerInfoError>() {
        return matches!(
            info_err.kind(),
            ConsumerInfoErrorKind::NotFound | ConsumerInfoErrorKind::StreamNotFound
        );
    }
    let text = err.to_string();
    text.contains("consumer not found") || text.contains("10014") || text.contains("10059")
}

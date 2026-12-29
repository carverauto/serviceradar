// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Dedicated `current_thread` + `LocalSet` bridge owning a `!Send`
//! [`Publisher`] with zero-allocation bounded slot submission, end-to-end
//! deadline enforcement, reconnect DNS refresh, and active peer policy hooks.

use std::{
    collections::VecDeque,
    future::Future,
    net::SocketAddr,
    path::Path,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Poll, Waker},
    thread::JoinHandle,
    time::Duration,
};

use bytes::Bytes;
use rustls::ClientConfig;
use thiserror::Error;
use tokio::sync::{Notify, watch};

use crate::{
    AuthConfig, ConfirmedAck, INLINE_PAYLOAD_LIMIT, PublishError, PublishTicket, Publisher,
    PublisherConfig, TlsConfig,
};

pub const MAX_INLINE_HEADERS: usize = 32;
pub const DEFAULT_MAX_IN_FLIGHT: usize = 256;
const POLICY_TICK_INTERVAL: Duration = Duration::from_millis(250);
const RECONNECT_BACKOFF: Duration = Duration::from_millis(250);

/// Active authorization hook bound to the actual publishing connection.
pub trait PeerAuthorizer: Send + Sync + 'static {
    /// Returns `Ok(())` if the publishing connection's verified peer is
    /// currently authorized. Must not allocate on the success path.
    fn ensure_authorized(&self) -> Result<(), String>;

    /// Called whenever the publishing socket disconnects or before a reconnect
    /// attempt so a stale verified peer cannot outlive its socket.
    fn on_disconnect(&self) {}

    /// Periodic policy reload called off the publish hot path.
    fn refresh_policy(&self) {}
}

/// Optional custom endpoint resolver (defaults to `tokio::net::lookup_host`).
pub type EndpointResolver = Arc<
    dyn Fn(&str, u16) -> Pin<Box<dyn Future<Output = std::io::Result<Vec<SocketAddr>>> + Send>>
        + Send
        + Sync,
>;

/// Errors returned while parsing endpoint specs or spawning a [`PushClient`].
#[derive(Debug, Error)]
pub enum WorkerConfigError {
    #[error("{0}")]
    Invalid(String),
    #[error("{context}: {source}")]
    Io {
        context: String,
        #[source]
        source: std::io::Error,
    },
    #[error("initial publish connect failed: {0}")]
    Connect(String),
}

/// Unresolved NATS endpoint template retained across reconnects for DNS refresh.
#[derive(Clone, Debug)]
pub struct EndpointSpec {
    pub host: String,
    pub port: u16,
    pub server_name: Option<String>,
    pub tls: Option<TlsConfig>,
    pub auth: AuthConfig,
}

/// Options for spawning a [`PushClient`] worker thread.
#[derive(Clone)]
pub struct PushClientOptions {
    pub thread_name: String,
    pub endpoints: Vec<EndpointSpec>,
    pub max_in_flight: usize,
    pub max_payload_bytes: usize,
    pub connect_timeout: Duration,
    pub ack_timeout: Duration,
    pub write_buf_capacity: usize,
    pub read_buf_capacity: usize,
    pub authorizer: Option<Arc<dyn PeerAuthorizer>>,
    pub resolver: Option<EndpointResolver>,
}

impl PushClientOptions {
    /// Builds options from parsed [`EndpointSpec`]s and an acknowledgement timeout.
    pub fn new(
        thread_name: impl Into<String>,
        endpoints: Vec<EndpointSpec>,
        ack_timeout: Duration,
    ) -> Self {
        let base = PublisherConfig::plain(SocketAddr::from(([127, 0, 0, 1], 4222)));
        Self {
            thread_name: thread_name.into(),
            endpoints,
            max_in_flight: DEFAULT_MAX_IN_FLIGHT,
            max_payload_bytes: base.max_payload_bytes,
            connect_timeout: base.connect_timeout,
            ack_timeout: ack_timeout.max(Duration::from_millis(50)),
            write_buf_capacity: base.write_buf_capacity,
            read_buf_capacity: base.read_buf_capacity,
            authorizer: None,
            resolver: None,
        }
    }

    /// Builds options from pre-resolved [`PublisherConfig`]s.
    pub fn from_publisher_configs(
        thread_name: impl Into<String>,
        configs: Vec<PublisherConfig>,
    ) -> Result<Self, WorkerConfigError> {
        let first = configs
            .first()
            .ok_or_else(|| {
                WorkerConfigError::Invalid("at least one NATS endpoint required".into())
            })?
            .clone();
        let endpoints = configs
            .into_iter()
            .map(|cfg| EndpointSpec {
                host: cfg.addr.ip().to_string(),
                port: cfg.addr.port(),
                server_name: cfg.server_name,
                tls: cfg.tls,
                auth: cfg.auth,
            })
            .collect();
        Ok(Self {
            thread_name: thread_name.into(),
            endpoints,
            max_in_flight: first.max_in_flight.max(1),
            max_payload_bytes: first.max_payload_bytes,
            connect_timeout: first.connect_timeout,
            ack_timeout: first.ack_timeout.max(Duration::from_millis(50)),
            write_buf_capacity: first.write_buf_capacity,
            read_buf_capacity: first.read_buf_capacity,
            authorizer: None,
            resolver: None,
        })
    }

    pub fn with_authorizer(mut self, authorizer: Option<Arc<dyn PeerAuthorizer>>) -> Self {
        self.authorizer = authorizer;
        self
    }

    pub fn with_resolver(mut self, resolver: EndpointResolver) -> Self {
        self.resolver = Some(resolver);
        self
    }
}

/// Small buffer stored inline on the stack/ring to avoid per-message heap
/// allocations for subjects, message IDs, stream names, and header pairs.
#[derive(Clone)]
pub enum SmallBytes<const N: usize> {
    Inline { buf: [u8; N], len: u16 },
    Heap(Bytes),
}

impl<const N: usize> SmallBytes<N> {
    pub fn from_slice(bytes: &[u8]) -> Self {
        if bytes.len() <= N {
            let mut buf = [0u8; N];
            buf[..bytes.len()].copy_from_slice(bytes);
            Self::Inline {
                buf,
                len: bytes.len() as u16,
            }
        } else {
            Self::Heap(Bytes::copy_from_slice(bytes))
        }
    }

    #[inline]
    pub fn as_slice(&self) -> &[u8] {
        match self {
            Self::Inline { buf, len } => &buf[..usize::from(*len)],
            Self::Heap(bytes) => bytes.as_ref(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PushErrorKind {
    PayloadTooLarge,
    InvalidInput(&'static str),
    NoResponders,
    BrokerError {
        code: u16,
        err_code: u16,
        description: String,
    },
    UnexpectedAck,
    Timeout,
    Disconnected,
    Unauthorized(String),
    Protocol(&'static str),
    Io(String),
}

/// Error returned by [`PushClient`] operations, recording whether the message
/// reached `Publisher::enqueue_with_headers` before failing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PushError {
    pub kind: PushErrorKind,
    pub attempted: bool,
}

impl PushError {
    pub fn pre_enqueue(kind: PushErrorKind) -> Self {
        Self {
            kind,
            attempted: false,
        }
    }

    pub fn post_enqueue(kind: PushErrorKind) -> Self {
        Self {
            kind,
            attempted: true,
        }
    }

    pub fn was_attempted(&self) -> bool {
        self.attempted
    }

    pub fn is_stream_missing(&self) -> bool {
        matches!(self.kind, PushErrorKind::NoResponders)
            || matches!(
                self.kind,
                PushErrorKind::BrokerError {
                    err_code: 10059 | 10060,
                    ..
                }
            )
    }

    fn from_publish_error(err: PublishError, attempted: bool) -> Self {
        let kind = match err {
            PublishError::QueueFull => PushErrorKind::Timeout,
            PublishError::IdleDriverActive => {
                PushErrorKind::Protocol("idle driver is already active")
            }
            PublishError::PayloadTooLarge => PushErrorKind::PayloadTooLarge,
            PublishError::InvalidInput(s) => PushErrorKind::InvalidInput(s),
            PublishError::NoResponders => PushErrorKind::NoResponders,
            PublishError::BrokerError {
                code,
                err_code,
                description,
            } => PushErrorKind::BrokerError {
                code,
                err_code,
                description,
            },
            PublishError::UnexpectedAck => PushErrorKind::UnexpectedAck,
            PublishError::Timeout => PushErrorKind::Timeout,
            PublishError::Disconnected => PushErrorKind::Disconnected,
            PublishError::Io(e) => PushErrorKind::Io(e.to_string()),
            PublishError::Protocol(s) => PushErrorKind::Protocol(s),
        };
        Self { kind, attempted }
    }
}

impl std::fmt::Display for PushError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match &self.kind {
            PushErrorKind::PayloadTooLarge => f.write_str("payload exceeds maximum allowed size"),
            PushErrorKind::InvalidInput(field) => write!(f, "invalid input: {field}"),
            PushErrorKind::NoResponders => {
                f.write_str("no responders available for publish subject")
            }
            PushErrorKind::BrokerError {
                code,
                err_code,
                description,
            } => write!(
                f,
                "broker rejected publish ({code}/{err_code}): {description}"
            ),
            PushErrorKind::UnexpectedAck => f.write_str("unexpected or mismatched PubAck"),
            PushErrorKind::Timeout => f.write_str("timed out waiting for broker PubAck"),
            PushErrorKind::Disconnected => f.write_str("disconnected from NATS server"),
            PushErrorKind::Unauthorized(reason) => {
                write!(f, "NATS cert policy unauthorized: {reason}")
            }
            PushErrorKind::Protocol(msg) => write!(f, "protocol error: {msg}"),
            PushErrorKind::Io(msg) => write!(f, "I/O error: {msg}"),
        }
    }
}

impl std::error::Error for PushError {}

struct PublishRequest {
    subject: SmallBytes<256>,
    expected_stream: SmallBytes<128>,
    expected_domain: Option<SmallBytes<128>>,
    msg_id: SmallBytes<128>,
    inline_headers: [(SmallBytes<64>, SmallBytes<128>); MAX_INLINE_HEADERS],
    inline_header_len: u8,
    overflow_headers: Option<Box<[(Bytes, Bytes)]>>,
    payload: Bytes,
}

impl PublishRequest {
    fn new(
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
    ) -> Self {
        let mut inline_headers = std::array::from_fn(|_| {
            (
                SmallBytes::Inline {
                    buf: [0u8; 64],
                    len: 0,
                },
                SmallBytes::Inline {
                    buf: [0u8; 128],
                    len: 0,
                },
            )
        });
        let inline_count = extra_headers.len().min(MAX_INLINE_HEADERS);
        for (dst, &(k, v)) in inline_headers[..inline_count]
            .iter_mut()
            .zip(&extra_headers[..inline_count])
        {
            *dst = (SmallBytes::from_slice(k), SmallBytes::from_slice(v));
        }
        let overflow_headers = if extra_headers.len() > MAX_INLINE_HEADERS {
            Some(
                extra_headers[MAX_INLINE_HEADERS..]
                    .iter()
                    .map(|&(k, v)| (Bytes::copy_from_slice(k), Bytes::copy_from_slice(v)))
                    .collect::<Vec<_>>()
                    .into_boxed_slice(),
            )
        } else {
            None
        };
        Self {
            subject: SmallBytes::from_slice(subject),
            expected_stream: SmallBytes::from_slice(expected_stream),
            expected_domain: expected_domain.map(SmallBytes::from_slice),
            msg_id: SmallBytes::from_slice(msg_id),
            inline_headers,
            inline_header_len: inline_count as u8,
            overflow_headers,
            payload,
        }
    }

    #[inline]
    fn collect_headers<'a>(&'a self, scratch: &mut Vec<(&'a [u8], &'a [u8])>) {
        scratch.clear();
        for (k, v) in &self.inline_headers[..usize::from(self.inline_header_len)] {
            scratch.push((k.as_slice(), v.as_slice()));
        }
        if let Some(overflow) = &self.overflow_headers {
            for (k, v) in overflow {
                scratch.push((k.as_ref(), v.as_ref()));
            }
        }
    }
}

struct QueuedPublish {
    slot_idx: usize,
    generation: u64,
    req: PublishRequest,
    deadline: tokio::time::Instant,
}

enum SlotStatus {
    Idle,
    Pending,
    Done(Result<ConfirmedAck, PushError>),
    Cancelled,
}

struct SlotState {
    generation: u64,
    status: SlotStatus,
    waker: Option<Waker>,
}

struct SlotCell {
    state: Mutex<SlotState>,
}

struct WorkerWake {
    pending: AtomicBool,
    waker: Mutex<Option<Waker>>,
}

impl WorkerWake {
    fn new() -> Self {
        Self {
            pending: AtomicBool::new(false),
            waker: Mutex::new(None),
        }
    }

    fn wake(&self) {
        self.pending.store(true, Ordering::Release);
        let guard = self.waker.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(waker) = guard.as_ref() {
            waker.wake_by_ref();
        }
    }

    fn register(&self, waker: &Waker) {
        let mut guard = self.waker.lock().unwrap_or_else(|e| e.into_inner());
        match guard.as_ref() {
            Some(existing) if existing.will_wake(waker) => {}
            _ => *guard = Some(waker.clone()),
        }
    }

    fn take_pending(&self) -> bool {
        self.pending.swap(false, Ordering::AcqRel)
    }
}

struct Shared {
    slots: Box<[SlotCell]>,
    free: Mutex<Vec<usize>>,
    slot_avail: Notify,
    queue: Mutex<VecDeque<QueuedPublish>>,
    wake: WorkerWake,
    reconnect_requested: AtomicBool,
    state_tx: watch::Sender<(u64, bool)>,
    state_rx: watch::Receiver<(u64, bool)>,
    shutdown: AtomicBool,
    closed: AtomicBool,
}

impl Shared {
    fn new(capacity: usize) -> Self {
        let cap = capacity.max(1);
        let slots = (0..cap)
            .map(|_| SlotCell {
                state: Mutex::new(SlotState {
                    generation: 0,
                    status: SlotStatus::Idle,
                    waker: None,
                }),
            })
            .collect::<Vec<_>>()
            .into_boxed_slice();
        let free = (0..cap).rev().collect::<Vec<_>>();
        let (state_tx, state_rx) = watch::channel((0u64, false));
        Self {
            slots,
            free: Mutex::new(free),
            slot_avail: Notify::new(),
            queue: Mutex::new(VecDeque::with_capacity(cap)),
            wake: WorkerWake::new(),
            reconnect_requested: AtomicBool::new(false),
            state_tx,
            state_rx,
            shutdown: AtomicBool::new(false),
            closed: AtomicBool::new(false),
        }
    }

    fn release_slot(&self, slot_idx: usize) {
        {
            let mut free = self.free.lock().unwrap_or_else(|e| e.into_inner());
            free.push(slot_idx);
        }
        self.slot_avail.notify_one();
    }

    fn complete_slot(
        &self,
        slot_idx: usize,
        generation: u64,
        result: Result<ConfirmedAck, PushError>,
    ) {
        enum Action {
            None,
            Wake(Waker),
            Free,
        }
        let action = {
            let mut state = self.slots[slot_idx]
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if state.generation != generation {
                Action::None
            } else {
                match state.status {
                    SlotStatus::Cancelled => {
                        state.status = SlotStatus::Idle;
                        state.waker = None;
                        Action::Free
                    }
                    SlotStatus::Pending => {
                        state.status = SlotStatus::Done(result);
                        match state.waker.take() {
                            Some(w) => Action::Wake(w),
                            None => Action::None,
                        }
                    }
                    SlotStatus::Idle | SlotStatus::Done(_) => Action::None,
                }
            }
        };
        match action {
            Action::None => {}
            Action::Wake(w) => w.wake(),
            Action::Free => self.release_slot(slot_idx),
        }
    }

    fn is_cancelled(&self, slot_idx: usize, generation: u64) -> bool {
        let mut state = self.slots[slot_idx]
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if state.generation == generation && matches!(state.status, SlotStatus::Cancelled) {
            state.status = SlotStatus::Idle;
            state.waker = None;
            drop(state);
            self.release_slot(slot_idx);
            return true;
        }
        false
    }
}

pub struct SlotFuture {
    shared: Arc<Shared>,
    slot_idx: usize,
    generation: u64,
    completed: bool,
}

impl Future for SlotFuture {
    type Output = Result<ConfirmedAck, PushError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let res = {
            let mut state = self.shared.slots[self.slot_idx]
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if state.generation != self.generation {
                Some(Err(PushError::pre_enqueue(PushErrorKind::Disconnected)))
            } else {
                match &state.status {
                    SlotStatus::Done(_) => {
                        let SlotStatus::Done(result) =
                            std::mem::replace(&mut state.status, SlotStatus::Idle)
                        else {
                            unreachable!()
                        };
                        state.waker = None;
                        Some(result)
                    }
                    SlotStatus::Pending => {
                        match state.waker.as_ref() {
                            Some(existing) if existing.will_wake(cx.waker()) => {}
                            _ => state.waker = Some(cx.waker().clone()),
                        }
                        None
                    }
                    SlotStatus::Idle | SlotStatus::Cancelled => {
                        state.status = SlotStatus::Idle;
                        state.waker = None;
                        Some(Err(PushError::pre_enqueue(PushErrorKind::Disconnected)))
                    }
                }
            }
        };
        if let Some(result) = res {
            self.completed = true;
            self.shared.release_slot(self.slot_idx);
            return Poll::Ready(result);
        }
        Poll::Pending
    }
}

impl Drop for SlotFuture {
    fn drop(&mut self) {
        if self.completed {
            return;
        }
        enum Action {
            None,
            Free,
            WakeWorker,
        }
        let action = {
            let mut state = self.shared.slots[self.slot_idx]
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if state.generation != self.generation {
                Action::None
            } else {
                match state.status {
                    SlotStatus::Done(_) => {
                        state.status = SlotStatus::Idle;
                        state.waker = None;
                        Action::Free
                    }
                    SlotStatus::Pending => {
                        state.status = SlotStatus::Cancelled;
                        state.waker = None;
                        Action::WakeWorker
                    }
                    SlotStatus::Idle | SlotStatus::Cancelled => Action::None,
                }
            }
        };
        match action {
            Action::None => {}
            Action::Free => self.shared.release_slot(self.slot_idx),
            Action::WakeWorker => self.shared.wake.wake(),
        }
    }
}

struct PushClientInner {
    shared: Arc<Shared>,
    authorizer: Option<Arc<dyn PeerAuthorizer>>,
    thread: Mutex<Option<JoinHandle<()>>>,
}

impl Drop for PushClientInner {
    fn drop(&mut self) {
        self.shared.shutdown.store(true, Ordering::Release);
        self.shared.wake.wake();
        if let Some(handle) = self.thread.lock().unwrap_or_else(|e| e.into_inner()).take()
            && handle.thread().id() != std::thread::current().id()
        {
            let _ = handle.join();
        }
    }
}

#[derive(Clone)]
pub struct PushClient {
    inner: Arc<PushClientInner>,
}

impl PushClient {
    pub fn is_closed(&self) -> bool {
        self.inner.shared.closed.load(Ordering::Acquire)
    }

    pub fn connection_generation(&self) -> (u64, bool) {
        *self.inner.shared.state_rx.borrow()
    }

    pub fn is_connected(&self) -> bool {
        !self.is_closed() && self.connection_generation().1 && self.ensure_authorized().is_ok()
    }

    pub fn ensure_authorized(&self) -> Result<(), String> {
        match &self.inner.authorizer {
            Some(auth) => auth.ensure_authorized(),
            None => Ok(()),
        }
    }

    pub fn subscribe_generation(&self) -> watch::Receiver<(u64, bool)> {
        self.inner.shared.state_tx.subscribe()
    }

    pub fn request_reconnect(&self) {
        self.inner
            .shared
            .reconnect_requested
            .store(true, Ordering::Release);
        self.inner.shared.wake.wake();
    }

    pub async fn connect(options: PushClientOptions) -> Result<Self, WorkerConfigError> {
        if options.endpoints.is_empty() {
            return Err(WorkerConfigError::Invalid(
                "at least one NATS endpoint required".into(),
            ));
        }
        let capacity = options.max_in_flight.max(1);
        let shared = Arc::new(Shared::new(capacity));
        let worker_shared = Arc::clone(&shared);
        let authorizer = options.authorizer.clone();
        let worker_authorizer = authorizer.clone();
        let thread_name = options.thread_name.clone();
        let (init_tx, init_rx) = tokio::sync::oneshot::channel::<Result<(), WorkerConfigError>>();

        let thread = std::thread::Builder::new()
            .name(thread_name)
            .spawn(move || {
                let rt = match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(rt) => rt,
                    Err(e) => {
                        let _ = init_tx.send(Err(WorkerConfigError::Connect(format!(
                            "failed to build jetstream-push current_thread runtime: {e}"
                        ))));
                        worker_shared.closed.store(true, Ordering::Release);
                        return;
                    }
                };
                let local = tokio::task::LocalSet::new();
                let mut pool = EndpointPool::new(&options);
                let entered_worker = local.block_on(&rt, async move {
                    let initial = match run_startup_with_shutdown(
                        &worker_shared,
                        pool.connect_initial(worker_authorizer.as_deref()),
                    )
                    .await
                    {
                        Some(Ok(pub_)) => {
                            let _ = worker_shared.state_tx.send((1, true));
                            if worker_shared.shutdown.load(Ordering::Acquire)
                                || init_tx.send(Ok(())).is_err()
                            {
                                worker_shared.closed.store(true, Ordering::Release);
                                return false;
                            }
                            pub_
                        }
                        Some(Err(e)) => {
                            let _ = init_tx.send(Err(e));
                            worker_shared.closed.store(true, Ordering::Release);
                            return false;
                        }
                        None => {
                            worker_shared.closed.store(true, Ordering::Release);
                            return false;
                        }
                    };
                    run_worker(worker_shared, pool, worker_authorizer, initial).await;
                    true
                });
                if !entered_worker {
                    rt.shutdown_background();
                }
            })
            .map_err(|source| WorkerConfigError::Io {
                context: "failed to spawn jetstream-push I/O thread".into(),
                source,
            })?;

        // Establish shutdown ownership before awaiting initialization so
        // cancelling this future at any point shuts down and joins the thread.
        let inner = Arc::new(PushClientInner {
            shared,
            authorizer,
            thread: Mutex::new(Some(thread)),
        });

        init_rx.await.map_err(|_| {
            WorkerConfigError::Connect("jetstream-push I/O thread exited during startup".into())
        })??;

        Ok(Self { inner })
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn submit_slot(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
        timeout: Duration,
    ) -> Result<SlotFuture, PushError> {
        let deadline = tokio::time::Instant::now() + timeout;
        let req = PublishRequest::new(
            subject,
            expected_stream,
            expected_domain,
            msg_id,
            extra_headers,
            payload,
        );
        let shared = &self.inner.shared;
        let slot_idx = loop {
            if shared.closed.load(Ordering::Acquire) {
                return Err(PushError::pre_enqueue(PushErrorKind::Disconnected));
            }
            if let Some(idx) = shared.free.lock().unwrap_or_else(|e| e.into_inner()).pop() {
                break idx;
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(PushError::pre_enqueue(PushErrorKind::Timeout));
            }
            let notified = shared.slot_avail.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if shared.closed.load(Ordering::Acquire) {
                return Err(PushError::pre_enqueue(PushErrorKind::Disconnected));
            }
            if let Some(idx) = shared.free.lock().unwrap_or_else(|e| e.into_inner()).pop() {
                break idx;
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return Err(PushError::pre_enqueue(PushErrorKind::Timeout));
            }
        };

        if tokio::time::Instant::now() >= deadline {
            shared.release_slot(slot_idx);
            return Err(PushError::pre_enqueue(PushErrorKind::Timeout));
        }

        let generation = {
            let mut state = shared.slots[slot_idx]
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            state.generation = state.generation.wrapping_add(1).max(1);
            state.status = SlotStatus::Pending;
            state.waker = None;
            state.generation
        };

        {
            let mut queue = shared.queue.lock().unwrap_or_else(|e| e.into_inner());
            queue.push_back(QueuedPublish {
                slot_idx,
                generation,
                req,
                deadline,
            });
        }
        shared.wake.wake();

        Ok(SlotFuture {
            shared: Arc::clone(shared),
            slot_idx,
            generation,
            completed: false,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn publish(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
        timeout: Duration,
    ) -> Result<ConfirmedAck, PushError> {
        let slot = self
            .submit_slot(
                subject,
                expected_stream,
                expected_domain,
                msg_id,
                extra_headers,
                payload,
                timeout,
            )
            .await?;
        slot.await
    }
}

struct EndpointPool {
    specs: Vec<EndpointSpec>,
    max_in_flight: usize,
    max_payload_bytes: usize,
    connect_timeout: Duration,
    ack_timeout: Duration,
    write_buf_capacity: usize,
    read_buf_capacity: usize,
    resolver: Option<EndpointResolver>,
    cached: Vec<PublisherConfig>,
    current_idx: usize,
}

impl EndpointPool {
    fn new(options: &PushClientOptions) -> Self {
        Self {
            specs: options.endpoints.clone(),
            max_in_flight: options.max_in_flight.max(1),
            max_payload_bytes: options.max_payload_bytes,
            connect_timeout: options.connect_timeout,
            ack_timeout: options.ack_timeout.max(Duration::from_millis(50)),
            write_buf_capacity: options.write_buf_capacity,
            read_buf_capacity: options.read_buf_capacity,
            resolver: options.resolver.clone(),
            cached: Vec::new(),
            current_idx: 0,
        }
    }

    async fn resolve_all(&mut self) -> Result<(), WorkerConfigError> {
        let mut resolved = Vec::new();
        let mut last_err = None;
        for spec in &self.specs {
            let lookup = async {
                match &self.resolver {
                    Some(resolver) => (resolver)(&spec.host, spec.port).await,
                    None => tokio::net::lookup_host((spec.host.as_str(), spec.port))
                        .await
                        .map(|iter| iter.collect::<Vec<_>>()),
                }
            };
            let addrs_res = match tokio::time::timeout(self.connect_timeout, lookup).await {
                Ok(res) => res,
                Err(_) => Err(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    format!("DNS resolution timed out after {:?}", self.connect_timeout),
                )),
            };
            match addrs_res {
                Ok(addrs) if !addrs.is_empty() => {
                    for addr in addrs {
                        let mut cfg = PublisherConfig::plain(addr);
                        cfg.server_name = spec.server_name.clone();
                        cfg.tls = spec.tls.clone();
                        cfg.auth = spec.auth.clone();
                        cfg.max_in_flight = self.max_in_flight;
                        cfg.max_payload_bytes = self.max_payload_bytes;
                        cfg.connect_timeout = self.connect_timeout;
                        cfg.ack_timeout = self.ack_timeout;
                        cfg.write_buf_capacity = self.write_buf_capacity;
                        cfg.read_buf_capacity = self.read_buf_capacity;
                        resolved.push(cfg);
                    }
                }
                Ok(_) => {
                    last_err = Some(format!(
                        "NATS endpoint {}:{} resolved to zero addresses",
                        spec.host, spec.port
                    ));
                }
                Err(err) => {
                    last_err = Some(format!(
                        "failed resolving NATS endpoint {}:{}: {err}",
                        spec.host, spec.port
                    ));
                }
            }
        }
        if resolved.is_empty() {
            return Err(WorkerConfigError::Connect(
                last_err.unwrap_or_else(|| "no NATS endpoints resolved".to_string()),
            ));
        }
        self.cached = resolved;
        self.current_idx = 0;
        Ok(())
    }

    async fn connect_initial(
        &mut self,
        authorizer: Option<&dyn PeerAuthorizer>,
    ) -> Result<Publisher, WorkerConfigError> {
        self.resolve_all().await?;
        self.connect_cached(0, None, authorizer)
            .await
            .map_err(WorkerConfigError::Connect)
    }

    async fn connect_cached(
        &mut self,
        start_idx: usize,
        skip_idx: Option<usize>,
        authorizer: Option<&dyn PeerAuthorizer>,
    ) -> Result<Publisher, String> {
        if self.cached.is_empty() {
            return Err("no resolved NATS endpoints".into());
        }
        let len = self.cached.len();
        let mut last_err = None;
        for offset in 0..len {
            let idx = (start_idx + offset) % len;
            if skip_idx == Some(idx) {
                continue;
            }
            if let Some(auth) = authorizer {
                auth.on_disconnect();
            }
            match Publisher::connect(self.cached[idx].clone()).await {
                Ok(publisher) => {
                    if let Some(auth) = authorizer
                        && let Err(reason) = auth.ensure_authorized()
                    {
                        auth.on_disconnect();
                        last_err =
                            Some(format!("peer policy rejected publishing socket: {reason}"));
                        continue;
                    }
                    self.current_idx = idx;
                    return Ok(publisher);
                }
                Err(err) => {
                    last_err = Some(err.to_string());
                }
            }
        }
        Err(last_err.unwrap_or_else(|| "all cached NATS endpoints failed".into()))
    }

    /// Reconnects an active or disconnected publisher, refreshing DNS resolution
    /// after exhausting the currently cached addresses.
    async fn reconnect(
        &mut self,
        existing: Option<&Publisher>,
        authorizer: Option<&dyn PeerAuthorizer>,
    ) -> Result<Option<Publisher>, String> {
        if let Some(auth) = authorizer {
            auth.refresh_policy();
            auth.on_disconnect();
        }
        let mut skip_idx = None;
        if let Some(pub_existing) = existing {
            match pub_existing.reconnect().await {
                Ok(_) => {
                    if let Some(auth) = authorizer
                        && auth.ensure_authorized().is_err()
                    {
                        auth.on_disconnect();
                        skip_idx = Some(self.current_idx);
                    } else {
                        return Ok(None);
                    }
                }
                Err(_) => {
                    skip_idx = Some(self.current_idx);
                }
            }
        }

        if !self.cached.is_empty() {
            let next_start = if self.cached.is_empty() {
                0
            } else {
                (self.current_idx + 1) % self.cached.len()
            };
            if let Ok(publisher) = self.connect_cached(next_start, skip_idx, authorizer).await {
                return Ok(Some(publisher));
            }
        }

        // Known addresses exhausted: refresh DNS resolution and try again.
        self.resolve_all().await.map_err(|e| e.to_string())?;
        self.connect_cached(0, None, authorizer).await.map(Some)
    }
}

async fn run_startup_with_shutdown<F, T>(shared: &Shared, fut: F) -> Option<T>
where
    F: Future<Output = T>,
{
    tokio::pin!(fut);
    std::future::poll_fn(|cx| {
        shared.wake.register(cx.waker());
        let _ = shared.wake.take_pending();
        if shared.shutdown.load(Ordering::Acquire) {
            return Poll::Ready(None);
        }
        match fut.as_mut().poll(cx) {
            Poll::Ready(val) => Poll::Ready(Some(val)),
            Poll::Pending => {
                if shared.shutdown.load(Ordering::Acquire) {
                    return Poll::Ready(None);
                }
                Poll::Pending
            }
        }
    })
    .await
}

struct ActiveTicket {
    slot_idx: usize,
    generation: u64,
    ticket: PublishTicket,
    deadline: tokio::time::Instant,
}

fn reap_queued_items(
    shared: &Shared,
    pending_cmd: &mut Option<QueuedPublish>,
    reap_buf: &mut Vec<QueuedPublish>,
    now: tokio::time::Instant,
) -> Option<tokio::time::Instant> {
    let mut earliest = None::<tokio::time::Instant>;

    if let Some(cmd) = pending_cmd.as_ref() {
        if shared.is_cancelled(cmd.slot_idx, cmd.generation) {
            *pending_cmd = None;
        } else if now >= cmd.deadline {
            let cmd = pending_cmd.take().unwrap();
            shared.complete_slot(
                cmd.slot_idx,
                cmd.generation,
                Err(PushError::pre_enqueue(PushErrorKind::Timeout)),
            );
        } else {
            earliest = Some(cmd.deadline);
        }
    }

    reap_buf.clear();
    {
        let mut q = shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        while let Some(cmd) = q.pop_front() {
            reap_buf.push(cmd);
        }
    }
    if reap_buf.is_empty() {
        return earliest;
    }

    let mut write_pos = 0;
    for read_pos in 0..reap_buf.len() {
        let slot_idx = reap_buf[read_pos].slot_idx;
        let generation = reap_buf[read_pos].generation;
        let deadline = reap_buf[read_pos].deadline;
        if shared.is_cancelled(slot_idx, generation) {
            continue;
        }
        if now >= deadline {
            shared.complete_slot(
                slot_idx,
                generation,
                Err(PushError::pre_enqueue(PushErrorKind::Timeout)),
            );
            continue;
        }
        earliest = Some(match earliest {
            Some(prev) => prev.min(deadline),
            None => deadline,
        });
        if write_pos != read_pos {
            reap_buf.swap(write_pos, read_pos);
        }
        write_pos += 1;
    }
    reap_buf.truncate(write_pos);

    if !reap_buf.is_empty() {
        let mut q = shared.queue.lock().unwrap_or_else(|e| e.into_inner());
        while let Some(cmd) = reap_buf.pop() {
            q.push_front(cmd);
        }
    }

    earliest
}

async fn drive_while_disconnected<F, T>(
    shared: &Shared,
    sleep: &mut Pin<&mut tokio::time::Sleep>,
    reap_buf: &mut Vec<QueuedPublish>,
    fut: F,
) -> Option<T>
where
    F: Future<Output = T>,
{
    tokio::pin!(fut);
    std::future::poll_fn(|cx| {
        shared.wake.register(cx.waker());
        let _ = shared.wake.take_pending();
        if shared.shutdown.load(Ordering::Acquire) {
            return Poll::Ready(None);
        }
        if let Poll::Ready(val) = fut.as_mut().poll(cx) {
            return Poll::Ready(Some(val));
        }
        let now = tokio::time::Instant::now();
        if let Some(earliest) = reap_queued_items(shared, &mut None, reap_buf, now) {
            sleep.as_mut().reset(earliest);
            let _ = sleep.as_mut().poll(cx);
        }
        if shared.shutdown.load(Ordering::Acquire) {
            return Poll::Ready(None);
        }
        if shared.wake.take_pending() {
            cx.waker().wake_by_ref();
        }
        Poll::Pending
    })
    .await
}

async fn run_worker(
    shared: Arc<Shared>,
    mut pool: EndpointPool,
    authorizer: Option<Arc<dyn PeerAuthorizer>>,
    initial: Publisher,
) {
    let capacity = shared.slots.len();
    let mut in_flight: Box<[Option<ActiveTicket>]> = (0..capacity)
        .map(|_| None)
        .collect::<Vec<_>>()
        .into_boxed_slice();
    let mut active_indices: Vec<usize> = Vec::with_capacity(capacity);
    let mut reap_buf: Vec<QueuedPublish> = Vec::with_capacity(capacity);
    let mut pending_cmd: Option<QueuedPublish> = None;
    let mut pending_cmd_needed: usize = 0;
    let mut publisher: Option<Publisher> = Some(initial);
    let mut push_gen: u64 = 1;
    let mut last_policy_refresh = tokio::time::Instant::now();
    let sleep = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(sleep);

    loop {
        if publisher.is_none() {
            let _ = shared.state_tx.send((push_gen, false));
            if shared.shutdown.load(Ordering::Acquire) {
                break;
            }
            let reconnect_res = drive_while_disconnected(
                &shared,
                &mut sleep,
                &mut reap_buf,
                pool.reconnect(None, authorizer.as_deref()),
            )
            .await;
            let Some(res) = reconnect_res else {
                break;
            };
            match res {
                Ok(Some(p)) => {
                    publisher = Some(p);
                    push_gen = push_gen.wrapping_add(1).max(1);
                    last_policy_refresh = tokio::time::Instant::now();
                    let _ = shared.state_tx.send((push_gen, true));
                }
                Ok(None) => unreachable!("reconnect(None) always returns Some(Publisher)"),
                Err(_) => {
                    fail_queued(&shared, &mut pending_cmd, || {
                        PushError::pre_enqueue(PushErrorKind::Disconnected)
                    });
                    let backoff_done = drive_while_disconnected(
                        &shared,
                        &mut sleep,
                        &mut reap_buf,
                        tokio::time::sleep(RECONNECT_BACKOFF),
                    )
                    .await;
                    if backoff_done.is_none() {
                        break;
                    }
                    continue;
                }
            }
        }

        let pub_ref = publisher.as_ref().expect("publisher connected");
        let mut needs_reconnect = false;
        let mut policy_revoked_reason: Option<String> = None;
        let mut wait_capacity_bytes: Option<usize> = None;

        std::future::poll_fn(|cx| {
            shared.wake.register(cx.waker());
            let _ = shared.wake.take_pending();

            if shared.reconnect_requested.swap(false, Ordering::AcqRel) {
                pub_ref.release_idle();
                needs_reconnect = true;
                return Poll::Ready(());
            }

            if let Some(auth) = &authorizer {
                let now = tokio::time::Instant::now();
                if now.saturating_duration_since(last_policy_refresh) >= POLICY_TICK_INTERVAL {
                    auth.refresh_policy();
                    last_policy_refresh = now;
                }
                if let Err(reason) = auth.ensure_authorized() {
                    pub_ref.release_idle();
                    fail_in_flight(
                        &shared,
                        &mut in_flight,
                        &mut active_indices,
                        Some(pub_ref),
                        || PushError::post_enqueue(PushErrorKind::Unauthorized(reason.clone())),
                    );
                    fail_queued(&shared, &mut pending_cmd, || {
                        PushError::pre_enqueue(PushErrorKind::Unauthorized(reason.clone()))
                    });
                    policy_revoked_reason = Some(reason);
                    needs_reconnect = true;
                    return Poll::Ready(());
                }
            }

            let mut i = 0;
            while i < active_indices.len() {
                let slot_idx = active_indices[i];
                let Some(active) = in_flight[slot_idx].as_ref() else {
                    active_indices.swap_remove(i);
                    continue;
                };
                if shared.is_cancelled(active.slot_idx, active.generation) {
                    pub_ref.cancel(active.ticket);
                    in_flight[slot_idx] = None;
                    active_indices.swap_remove(i);
                    continue;
                }
                match pub_ref.poll_ack(active.ticket, cx) {
                    Poll::Ready(Ok(ack)) => {
                        let active = in_flight[slot_idx].take().unwrap();
                        shared.complete_slot(active.slot_idx, active.generation, Ok(ack));
                        active_indices.swap_remove(i);
                    }
                    Poll::Ready(Err(err)) => {
                        let active = in_flight[slot_idx].take().unwrap();
                        if matches!(
                            err,
                            PublishError::Disconnected
                                | PublishError::Io(_)
                                | PublishError::Protocol(_)
                        ) {
                            needs_reconnect = true;
                        }
                        shared.complete_slot(
                            active.slot_idx,
                            active.generation,
                            Err(PushError::from_publish_error(err, true)),
                        );
                        active_indices.swap_remove(i);
                    }
                    Poll::Pending => {
                        i += 1;
                    }
                }
            }

            if needs_reconnect {
                return Poll::Ready(());
            }

            let now = tokio::time::Instant::now();
            loop {
                if active_indices.len() >= pub_ref.capacity() {
                    break;
                }
                let next_cmd = if let Some(cmd) = pending_cmd.take() {
                    Some(cmd)
                } else {
                    let mut q = shared.queue.lock().unwrap_or_else(|e| e.into_inner());
                    q.pop_front()
                };
                let Some(cmd) = next_cmd else {
                    break;
                };
                if shared.is_cancelled(cmd.slot_idx, cmd.generation) {
                    continue;
                }
                if now >= cmd.deadline {
                    shared.complete_slot(
                        cmd.slot_idx,
                        cmd.generation,
                        Err(PushError::pre_enqueue(PushErrorKind::Timeout)),
                    );
                    continue;
                }
                if let Some(auth) = &authorizer
                    && let Err(reason) = auth.ensure_authorized()
                {
                    shared.complete_slot(
                        cmd.slot_idx,
                        cmd.generation,
                        Err(PushError::pre_enqueue(PushErrorKind::Unauthorized(
                            reason.clone(),
                        ))),
                    );
                    pub_ref.release_idle();
                    fail_in_flight(
                        &shared,
                        &mut in_flight,
                        &mut active_indices,
                        Some(pub_ref),
                        || PushError::post_enqueue(PushErrorKind::Unauthorized(reason.clone())),
                    );
                    fail_queued(&shared, &mut pending_cmd, || {
                        PushError::pre_enqueue(PushErrorKind::Unauthorized(reason.clone()))
                    });
                    policy_revoked_reason = Some(reason);
                    needs_reconnect = true;
                    break;
                }

                let mut inline_hdrs = [(&[][..], &[][..]); MAX_INLINE_HEADERS];
                let mut overflow_hdr_vec: Vec<(&[u8], &[u8])> = Vec::new();
                let hdr_slice: &[(&[u8], &[u8])] = if cmd.req.overflow_headers.is_none() {
                    let n = usize::from(cmd.req.inline_header_len);
                    for (dst, (k, v)) in inline_hdrs[..n]
                        .iter_mut()
                        .zip(&cmd.req.inline_headers[..n])
                    {
                        *dst = (k.as_slice(), v.as_slice());
                    }
                    &inline_hdrs[..n]
                } else {
                    cmd.req.collect_headers(&mut overflow_hdr_vec);
                    &overflow_hdr_vec
                };

                let enqueue_res = if cmd.req.payload.len() <= INLINE_PAYLOAD_LIMIT {
                    match pub_ref.enqueue_slice_with_headers(
                        cmd.req.subject.as_slice(),
                        cmd.req.expected_stream.as_slice(),
                        cmd.req.expected_domain.as_ref().map(SmallBytes::as_slice),
                        cmd.req.msg_id.as_slice(),
                        hdr_slice,
                        cmd.req.payload.as_ref(),
                    ) {
                        Err(PublishError::QueueFull) => pub_ref.enqueue_with_headers(
                            cmd.req.subject.as_slice(),
                            cmd.req.expected_stream.as_slice(),
                            cmd.req.expected_domain.as_ref().map(SmallBytes::as_slice),
                            cmd.req.msg_id.as_slice(),
                            hdr_slice,
                            cmd.req.payload.clone(),
                        ),
                        other => other,
                    }
                } else {
                    pub_ref.enqueue_with_headers(
                        cmd.req.subject.as_slice(),
                        cmd.req.expected_stream.as_slice(),
                        cmd.req.expected_domain.as_ref().map(SmallBytes::as_slice),
                        cmd.req.msg_id.as_slice(),
                        hdr_slice,
                        cmd.req.payload.clone(),
                    )
                };
                let queue_full_needed = if matches!(enqueue_res, Err(PublishError::QueueFull)) {
                    // On QueueFull the inline attempt already fell back to vectored
                    // enqueue_with_headers, which only requires header bytes in write_buf.
                    Some(pub_ref.header_overhead_bound_with_headers(
                        cmd.req.subject.as_slice().len(),
                        cmd.req.expected_stream.as_slice().len(),
                        cmd.req.msg_id.as_slice().len(),
                        hdr_slice,
                    ))
                } else {
                    None
                };
                match enqueue_res {
                    Ok(ticket) => {
                        pub_ref.release_idle();
                        let slot_idx = cmd.slot_idx;
                        let generation = cmd.generation;
                        let deadline = cmd.deadline;
                        match pub_ref.poll_ack(ticket, cx) {
                            Poll::Ready(Ok(ack)) => {
                                shared.complete_slot(slot_idx, generation, Ok(ack));
                            }
                            Poll::Ready(Err(err)) => {
                                if matches!(
                                    err,
                                    PublishError::Disconnected
                                        | PublishError::Io(_)
                                        | PublishError::Protocol(_)
                                ) {
                                    needs_reconnect = true;
                                }
                                shared.complete_slot(
                                    slot_idx,
                                    generation,
                                    Err(PushError::from_publish_error(err, true)),
                                );
                                if needs_reconnect {
                                    break;
                                }
                            }
                            Poll::Pending => {
                                in_flight[slot_idx] = Some(ActiveTicket {
                                    slot_idx,
                                    generation,
                                    ticket,
                                    deadline,
                                });
                                active_indices.push(slot_idx);
                            }
                        }
                    }
                    Err(PublishError::QueueFull) => {
                        pending_cmd_needed = queue_full_needed.unwrap_or(0);
                        pending_cmd = Some(cmd);
                        if active_indices.is_empty() {
                            pub_ref.release_idle();
                            wait_capacity_bytes = Some(pending_cmd_needed);
                            return Poll::Ready(());
                        }
                        break;
                    }
                    Err(
                        err @ (PublishError::Disconnected
                        | PublishError::Io(_)
                        | PublishError::Protocol(_)),
                    ) => {
                        needs_reconnect = true;
                        shared.complete_slot(
                            cmd.slot_idx,
                            cmd.generation,
                            Err(PushError::from_publish_error(err, false)),
                        );
                        break;
                    }
                    Err(err) => {
                        shared.complete_slot(
                            cmd.slot_idx,
                            cmd.generation,
                            Err(PushError::from_publish_error(err, false)),
                        );
                    }
                }
            }

            if needs_reconnect {
                return Poll::Ready(());
            }

            let now = tokio::time::Instant::now();
            let mut earliest = None::<tokio::time::Instant>;
            let prev_active_len = active_indices.len();
            let mut j = 0;
            while j < active_indices.len() {
                let slot_idx = active_indices[j];
                let Some(active) = in_flight[slot_idx].as_ref() else {
                    active_indices.swap_remove(j);
                    continue;
                };
                if now >= active.deadline {
                    let active = in_flight[slot_idx].take().unwrap();
                    pub_ref.cancel(active.ticket);
                    shared.complete_slot(
                        active.slot_idx,
                        active.generation,
                        Err(PushError::post_enqueue(PushErrorKind::Timeout)),
                    );
                    active_indices.swap_remove(j);
                } else {
                    earliest = Some(match earliest {
                        Some(prev) => prev.min(active.deadline),
                        None => active.deadline,
                    });
                    j += 1;
                }
            }

            let queue_non_empty = !shared
                .queue
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_empty();
            if (pending_cmd.is_some() || queue_non_empty)
                && let Some(q_earliest) =
                    reap_queued_items(&shared, &mut pending_cmd, &mut reap_buf, now)
            {
                earliest = Some(match earliest {
                    Some(prev) => prev.min(q_earliest),
                    None => q_earliest,
                });
            }
            if pending_cmd.is_some() && active_indices.is_empty() {
                pub_ref.release_idle();
                wait_capacity_bytes = Some(pending_cmd_needed);
                return Poll::Ready(());
            }

            let queue_empty = shared
                .queue
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_empty();
            if shared.shutdown.load(Ordering::Acquire)
                && queue_empty
                && pending_cmd.is_none()
                && active_indices.is_empty()
            {
                pub_ref.release_idle();
                return Poll::Ready(());
            }

            if active_indices.is_empty()
                && pending_cmd.is_none()
                && let Poll::Ready(Err(_)) = pub_ref.poll_idle(cx)
            {
                needs_reconnect = true;
                return Poll::Ready(());
            }

            let wake_at = match (earliest, authorizer.is_some()) {
                (Some(dl), true) => dl.min(now + POLICY_TICK_INTERVAL),
                (Some(dl), false) => dl,
                (None, true) => now + POLICY_TICK_INTERVAL,
                (None, false) => now + Duration::from_secs(3600),
            };
            sleep.as_mut().reset(wake_at);
            let _ = sleep.as_mut().poll(cx);

            if shared.wake.take_pending()
                || (active_indices.len() < prev_active_len
                    && (pending_cmd.is_some() || !queue_empty)
                    && active_indices.len() < pub_ref.capacity())
            {
                cx.waker().wake_by_ref();
            }
            Poll::Pending
        })
        .await;

        if let Some(needed) = wait_capacity_bytes {
            let wait_fut = pub_ref.wait_capacity(needed);
            tokio::pin!(wait_fut);
            let wait_res = std::future::poll_fn(|cx| {
                shared.wake.register(cx.waker());
                let _ = shared.wake.take_pending();
                if shared.reconnect_requested.swap(false, Ordering::AcqRel) {
                    needs_reconnect = true;
                    return Poll::Ready(Ok(()));
                }
                if shared.shutdown.load(Ordering::Acquire) {
                    return Poll::Ready(Err(PublishError::Disconnected));
                }
                if let Poll::Ready(res) = wait_fut.as_mut().poll(cx) {
                    return Poll::Ready(res);
                }
                let now = tokio::time::Instant::now();
                let earliest = reap_queued_items(&shared, &mut pending_cmd, &mut reap_buf, now);
                if pending_cmd.is_none() {
                    return Poll::Ready(Ok(()));
                }
                if let Some(dl) = earliest {
                    sleep.as_mut().reset(dl);
                    let _ = sleep.as_mut().poll(cx);
                }
                if shared.wake.take_pending() {
                    cx.waker().wake_by_ref();
                }
                Poll::Pending
            })
            .await;

            if !needs_reconnect && let Err(err) = wait_res {
                if matches!(
                    err,
                    PublishError::Disconnected | PublishError::Io(_) | PublishError::Protocol(_)
                ) {
                    needs_reconnect = true;
                } else if let Some(cmd) = pending_cmd.take() {
                    shared.complete_slot(
                        cmd.slot_idx,
                        cmd.generation,
                        Err(PushError::from_publish_error(err, false)),
                    );
                }
            }
            if !needs_reconnect {
                continue;
            }
        }

        if needs_reconnect {
            let _ = shared.state_tx.send((push_gen, false));
            if let Some(reason) = policy_revoked_reason.take() {
                fail_in_flight(
                    &shared,
                    &mut in_flight,
                    &mut active_indices,
                    publisher.as_ref(),
                    || PushError::post_enqueue(PushErrorKind::Unauthorized(reason.clone())),
                );
                fail_queued(&shared, &mut pending_cmd, || {
                    PushError::pre_enqueue(PushErrorKind::Unauthorized(reason.clone()))
                });
                if let Some(auth) = &authorizer {
                    auth.on_disconnect();
                }
                publisher = None;
                if shared.shutdown.load(Ordering::Acquire) {
                    break;
                }
                let backoff_done = drive_while_disconnected(
                    &shared,
                    &mut sleep,
                    &mut reap_buf,
                    tokio::time::sleep(RECONNECT_BACKOFF),
                )
                .await;
                if backoff_done.is_none() {
                    break;
                }
                continue;
            }
            fail_in_flight(
                &shared,
                &mut in_flight,
                &mut active_indices,
                publisher.as_ref(),
                || PushError::post_enqueue(PushErrorKind::Disconnected),
            );
            fail_queued(&shared, &mut pending_cmd, || {
                PushError::pre_enqueue(PushErrorKind::Disconnected)
            });
            if let Some(auth) = &authorizer {
                auth.on_disconnect();
            }
            if shared.shutdown.load(Ordering::Acquire) {
                break;
            }
            let reconnect_res = drive_while_disconnected(
                &shared,
                &mut sleep,
                &mut reap_buf,
                pool.reconnect(publisher.as_ref(), authorizer.as_deref()),
            )
            .await;
            let Some(res) = reconnect_res else {
                break;
            };
            match res {
                Ok(Some(new_pub)) => {
                    publisher = Some(new_pub);
                    push_gen = push_gen.wrapping_add(1).max(1);
                    last_policy_refresh = tokio::time::Instant::now();
                    let _ = shared.state_tx.send((push_gen, true));
                }
                Ok(None) => {
                    push_gen = push_gen.wrapping_add(1).max(1);
                    last_policy_refresh = tokio::time::Instant::now();
                    let _ = shared.state_tx.send((push_gen, true));
                }
                Err(_) => {
                    publisher = None;
                }
            }
            continue;
        }

        let queue_empty = shared
            .queue
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_empty();
        if shared.shutdown.load(Ordering::Acquire)
            && queue_empty
            && pending_cmd.is_none()
            && active_indices.is_empty()
        {
            break;
        }
    }

    let _ = shared.state_tx.send((push_gen, false));
    if let Some(auth) = &authorizer {
        auth.on_disconnect();
    }
    fail_in_flight(
        &shared,
        &mut in_flight,
        &mut active_indices,
        publisher.as_ref(),
        || PushError::post_enqueue(PushErrorKind::Disconnected),
    );
    fail_queued(&shared, &mut pending_cmd, || {
        PushError::pre_enqueue(PushErrorKind::Disconnected)
    });
    shared.closed.store(true, Ordering::Release);
    shared.slot_avail.notify_waiters();
}

fn fail_queued(
    shared: &Shared,
    pending_cmd: &mut Option<QueuedPublish>,
    make_err: impl Fn() -> PushError,
) {
    if let Some(cmd) = pending_cmd.take() {
        shared.complete_slot(cmd.slot_idx, cmd.generation, Err(make_err()));
    }
    loop {
        let next = {
            let mut q = shared.queue.lock().unwrap_or_else(|e| e.into_inner());
            q.pop_front()
        };
        let Some(cmd) = next else {
            break;
        };
        shared.complete_slot(cmd.slot_idx, cmd.generation, Err(make_err()));
    }
}

fn fail_in_flight(
    shared: &Shared,
    in_flight: &mut [Option<ActiveTicket>],
    active_indices: &mut Vec<usize>,
    pub_ref: Option<&Publisher>,
    make_err: impl Fn() -> PushError,
) {
    for idx in active_indices.drain(..) {
        if let Some(active) = in_flight[idx].take() {
            if let Some(p) = pub_ref {
                p.cancel(active.ticket);
            }
            shared.complete_slot(active.slot_idx, active.generation, Err(make_err()));
        }
    }
}

pub fn parse_nats_creds(contents: &str) -> Result<AuthConfig, WorkerConfigError> {
    let jwt = extract_creds_block(
        contents,
        "-----BEGIN NATS USER JWT-----",
        "------END NATS USER JWT------",
    )
    .ok_or_else(|| {
        WorkerConfigError::Invalid("missing NATS USER JWT block in creds file".into())
    })?;
    let seed = extract_creds_block(
        contents,
        "-----BEGIN USER NKEY SEED-----",
        "------END USER NKEY SEED------",
    )
    .ok_or_else(|| {
        WorkerConfigError::Invalid("missing USER NKEY SEED block in creds file".into())
    })?;
    Ok(AuthConfig::Creds { jwt, seed })
}

fn extract_creds_block(contents: &str, begin: &str, end: &str) -> Option<String> {
    let start = contents.find(begin)? + begin.len();
    let rest = &contents[start..];
    let finish = rest.find(end)?;
    let trimmed = rest[..finish].trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_owned())
    }
}

/// Parses comma-separated NATS URLs and credential/TLS inputs into reusable
/// [`EndpointSpec`]s. DNS resolution is deferred to the worker so reconnects
/// can refresh retired addresses.
#[allow(clippy::too_many_arguments)]
pub fn parse_endpoint_specs(
    nats_url: &str,
    creds_file: Option<&Path>,
    tls_required: bool,
    tls_first: bool,
    ca_path: Option<&Path>,
    client_cert_path: Option<&Path>,
    client_key_path: Option<&Path>,
    managed_tls: Option<Arc<ClientConfig>>,
) -> Result<Vec<EndpointSpec>, WorkerConfigError> {
    let base_auth = if let Some(path) = creds_file {
        let raw = std::fs::read_to_string(path).map_err(|source| WorkerConfigError::Io {
            context: format!("failed reading NATS creds file {}", path.display()),
            source,
        })?;
        parse_nats_creds(&raw)?
    } else {
        AuthConfig::None
    };

    let (ca_pem, client_cert_pem, client_key_pem) = if managed_tls.is_some() {
        (None, None, None)
    } else {
        let ca_pem = match ca_path {
            Some(path) => Some(std::fs::read(path).map_err(|source| WorkerConfigError::Io {
                context: format!("failed reading NATS CA file {}", path.display()),
                source,
            })?),
            None => None,
        };
        let (cert_pem, key_pem) = match (client_cert_path, client_key_path) {
            (Some(cert), Some(key)) => (
                Some(std::fs::read(cert).map_err(|source| WorkerConfigError::Io {
                    context: format!("failed reading NATS client cert {}", cert.display()),
                    source,
                })?),
                Some(std::fs::read(key).map_err(|source| WorkerConfigError::Io {
                    context: format!("failed reading NATS client key {}", key.display()),
                    source,
                })?),
            ),
            _ => (None, None),
        };
        (ca_pem, cert_pem, key_pem)
    };

    let mut specs = Vec::new();
    for raw_entry in nats_url.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let (scheme_tls, rest) = if let Some(s) = raw_entry.strip_prefix("tls://") {
            (true, s)
        } else if let Some(s) = raw_entry.strip_prefix("nats://") {
            (false, s)
        } else if raw_entry.contains("://") {
            return Err(WorkerConfigError::Invalid(format!(
                "unsupported NATS URL scheme in {raw_entry:?}"
            )));
        } else {
            (false, raw_entry)
        };

        if rest.contains('@') {
            return Err(WorkerConfigError::Invalid(
                "URL userinfo/token auth is unsupported by jetstream-push; use creds_file or mTLS"
                    .into(),
            ));
        }
        let host_port = rest.trim_end_matches('/');
        let (host, port) = split_host_port(host_port)?;

        let tls = if let Some(client_config) = &managed_tls {
            Some(TlsConfig::from_client_config(
                Arc::clone(client_config),
                tls_first,
            ))
        } else {
            let want_tls = tls_required
                || scheme_tls
                || tls_first
                || ca_pem.is_some()
                || (client_cert_pem.is_some() && client_key_pem.is_some());
            if want_tls {
                let ca = ca_pem.clone().ok_or_else(|| {
                    WorkerConfigError::Invalid(format!(
                        "NATS TLS is enabled for {raw_entry:?} but no CA certificate path was configured"
                    ))
                })?;
                Some(TlsConfig {
                    ca_pem: ca,
                    client_cert_pem: client_cert_pem.clone(),
                    client_key_pem: client_key_pem.clone(),
                    tls_first,
                    client_config: None,
                })
            } else {
                None
            }
        };

        specs.push(EndpointSpec {
            host: host.to_owned(),
            port,
            server_name: Some(host.to_owned()),
            tls,
            auth: base_auth.clone(),
        });
    }

    if specs.is_empty() {
        return Err(WorkerConfigError::Invalid(format!(
            "no NATS endpoints found in nats_url {nats_url:?}"
        )));
    }
    Ok(specs)
}

fn split_host_port(input: &str) -> Result<(&str, u16), WorkerConfigError> {
    if let Some(after_bracket) = input.strip_prefix('[') {
        let end = after_bracket.find(']').ok_or_else(|| {
            WorkerConfigError::Invalid(format!("invalid IPv6 NATS endpoint {input:?}"))
        })?;
        let host = &after_bracket[..end];
        let rest = &after_bracket[end + 1..];
        let port = if let Some(p) = rest.strip_prefix(':') {
            p.parse::<u16>().map_err(|_| {
                WorkerConfigError::Invalid(format!("invalid port in NATS endpoint {input:?}"))
            })?
        } else if rest.is_empty() {
            4222
        } else {
            return Err(WorkerConfigError::Invalid(format!(
                "invalid IPv6 NATS endpoint {input:?}"
            )));
        };
        return Ok((host, port));
    }
    match input.rsplit_once(':') {
        Some((host, port_str)) if !host.contains(':') => {
            let port = port_str.parse::<u16>().map_err(|_| {
                WorkerConfigError::Invalid(format!("invalid port in NATS endpoint {input:?}"))
            })?;
            Ok((host, port))
        }
        _ => Ok((input, 4222)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::AtomicUsize;

    fn spawn_stalled_mock_nats() -> (SocketAddr, std::sync::mpsc::Sender<()>) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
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
        (addr, stop_tx)
    }

    fn spawn_acking_mock_nats(stream_name: &'static str) -> (SocketAddr, Arc<AtomicBool>) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        listener.set_nonblocking(true).expect("nonblocking");
        let addr = listener.local_addr().expect("addr");
        let stop = Arc::new(AtomicBool::new(false));
        let stop_srv = Arc::clone(&stop);
        std::thread::spawn(move || {
            while !stop_srv.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let stop_conn = Arc::clone(&stop_srv);
                        std::thread::spawn(move || {
                            let _ = stream.set_read_timeout(Some(Duration::from_millis(50)));
                            let _ = stream.write_all(
                                b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
                            );
                            let _ = stream.flush();
                            let mut reader = BufReader::new(stream.try_clone().expect("clone"));
                            let mut sid = String::from("1");
                            let mut seq = 0u64;
                            while !stop_conn.load(Ordering::Acquire) {
                                let mut line = String::new();
                                match reader.read_line(&mut line) {
                                    Ok(0) => break,
                                    Ok(_) => {}
                                    Err(e)
                                        if matches!(
                                            e.kind(),
                                            std::io::ErrorKind::WouldBlock
                                                | std::io::ErrorKind::TimedOut
                                        ) =>
                                    {
                                        continue;
                                    }
                                    Err(_) => break,
                                }
                                let parts: Vec<_> = line.split_whitespace().collect();
                                match parts.first().copied() {
                                    Some("PING") => {
                                        if stream.write_all(b"PONG\r\n").is_err() {
                                            break;
                                        }
                                        let _ = stream.flush();
                                    }
                                    Some("SUB") => {
                                        if let Some(s) = parts.last() {
                                            sid = (*s).to_string();
                                        }
                                    }
                                    Some("HPUB") => {
                                        let reply = parts[2];
                                        let total: usize = parts[4].parse().unwrap_or(0);
                                        let mut body = vec![0u8; total + 2];
                                        if reader.read_exact(&mut body).is_err() {
                                            break;
                                        }
                                        seq += 1;
                                        let ack =
                                            format!(r#"{{"stream":"{stream_name}","seq":{seq}}}"#);
                                        let msg =
                                            format!("MSG {reply} {sid} {}\r\n{ack}\r\n", ack.len());
                                        if stream.write_all(msg.as_bytes()).is_err() {
                                            break;
                                        }
                                        let _ = stream.flush();
                                    }
                                    _ => {}
                                }
                            }
                        });
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    Err(_) => break,
                }
            }
        });
        (addr, stop)
    }

    #[tokio::test]
    async fn admission_and_reconnect_respect_original_publish_deadline() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let accepts = Arc::new(AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);
        let (_hold_tx, hold_rx) = std::sync::mpsc::channel::<()>();

        // First connection completes handshake then drops; second connection stalls
        // silently without sending INFO so reconnect blocks until connect_timeout.
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                accepts_srv.fetch_add(1, Ordering::AcqRel);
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
                std::thread::sleep(Duration::from_millis(30));
                drop(stream);
            }
            if let Ok((_stalled_stream, _)) = listener.accept() {
                accepts_srv.fetch_add(1, Ordering::AcqRel);
                let _ = hold_rx.recv();
            }
        });

        let mut cfg = PublisherConfig::plain(addr);
        cfg.connect_timeout = Duration::from_secs(5);
        cfg.max_in_flight = 1;
        let opts = PushClientOptions::from_publisher_configs("test-deadline", vec![cfg]).unwrap();
        let push = PushClient::connect(opts).await.expect("connect");

        // Wait until the worker drops socket 1 and is actively blocked inside
        // reconnect handshake on stalled socket 2.
        tokio::time::timeout(Duration::from_secs(2), async {
            while accepts.load(Ordering::Acquire) < 2 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("worker entered stalled reconnect");
        let started = tokio::time::Instant::now();
        let err = push
            .publish(
                b"test.subj",
                b"TEST",
                None,
                b"id-1",
                &[],
                Bytes::from_static(b"payload"),
                Duration::from_millis(150),
            )
            .await
            .expect_err("expected timeout during slow reconnect");
        let elapsed = started.elapsed();
        assert_eq!(err.kind, PushErrorKind::Timeout);
        assert!(!err.was_attempted());
        assert!(
            elapsed < Duration::from_secs(1),
            "publish waited {elapsed:?} instead of 150ms deadline"
        );
    }

    #[tokio::test]
    async fn slot_admission_wait_is_bounded_by_original_deadline() {
        let (addr, _stop) = spawn_stalled_mock_nats();
        let mut cfg = PublisherConfig::plain(addr);
        cfg.max_in_flight = 1;
        let opts = PushClientOptions::from_publisher_configs("test-admit", vec![cfg]).unwrap();
        let push = PushClient::connect(opts).await.expect("connect");

        // Occupy the sole slot with a long timeout.
        let holder = push
            .submit_slot(
                b"test.subj",
                b"TEST",
                None,
                b"id-hold",
                &[],
                Bytes::from_static(b"payload"),
                Duration::from_secs(5),
            )
            .await
            .expect("slot 0");

        let started = tokio::time::Instant::now();
        let err = push
            .publish(
                b"test.subj",
                b"TEST",
                None,
                b"id-wait",
                &[],
                Bytes::from_static(b"payload"),
                Duration::from_millis(120),
            )
            .await
            .expect_err("expected admission timeout");
        assert_eq!(err.kind, PushErrorKind::Timeout);
        assert!(!err.was_attempted());
        assert!(started.elapsed() < Duration::from_secs(1));
        drop(holder);
    }

    #[tokio::test]
    async fn reconnect_refreshes_dns_resolution_after_address_retires() {
        let (addr1, stop1) = spawn_acking_mock_nats("TEST");
        let (addr2, stop2) = spawn_acking_mock_nats("TEST");
        let target = Arc::new(Mutex::new(addr1));
        let target_res = Arc::clone(&target);
        let resolver: EndpointResolver = Arc::new(move |_host, _port| {
            let addr = *target_res.lock().unwrap();
            Box::pin(async move { Ok(vec![addr]) })
        });
        let opts = PushClientOptions::new(
            "test-dns",
            vec![EndpointSpec {
                host: "broker.synthetic.invalid".into(),
                port: 4222,
                server_name: Some("broker.synthetic.invalid".into()),
                tls: None,
                auth: AuthConfig::None,
            }],
            Duration::from_secs(2),
        )
        .with_resolver(resolver);

        let push = PushClient::connect(opts).await.expect("connect addr1");
        let ack1 = push
            .publish(
                b"test.subj",
                b"TEST",
                None,
                b"msg-1",
                &[],
                Bytes::from_static(b"one"),
                Duration::from_secs(2),
            )
            .await
            .expect("ack on addr1");
        assert_eq!(ack1.sequence, 1);

        // Retire addr1 and point DNS at addr2.
        stop1.store(true, Ordering::Release);
        *target.lock().unwrap() = addr2;
        push.request_reconnect();

        let mut gen_rx = push.subscribe_generation();
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let (generation, connected) = *gen_rx.borrow_and_update();
                if generation >= 2 && connected {
                    break;
                }
                gen_rx.changed().await.expect("state channel");
            }
        })
        .await
        .expect("reconnected to refreshed address");

        let ack2 = push
            .publish(
                b"test.subj",
                b"TEST",
                None,
                b"msg-2",
                &[],
                Bytes::from_static(b"two"),
                Duration::from_secs(2),
            )
            .await
            .expect("ack on addr2");
        assert_eq!(ack2.sequence, 1);
        stop2.store(true, Ordering::Release);
    }

    #[tokio::test]
    async fn cancelling_connect_during_startup_terminates_worker_thread() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let accepts = Arc::new(AtomicUsize::new(0));
        let accepts_srv = Arc::clone(&accepts);
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        std::thread::spawn(move || {
            if let Ok((stream, _)) = listener.accept() {
                accepts_srv.fetch_add(1, Ordering::AcqRel);
                // Hold open until client closes its socket upon startup cancellation.
                let mut reader = BufReader::new(stream);
                let mut buf = [0u8; 16];
                let _ = reader.read(&mut buf);
                let _ = done_tx.send(());
            }
        });

        let mut cfg = PublisherConfig::plain(addr);
        cfg.connect_timeout = Duration::from_secs(10);
        let opts = PushClientOptions::from_publisher_configs("test-cancel", vec![cfg]).unwrap();
        let res = tokio::time::timeout(Duration::from_millis(120), PushClient::connect(opts)).await;
        assert!(res.is_err(), "expected connect timeout/cancellation");

        // Server must promptly observe EOF because the worker thread exited and closed TCP.
        done_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("worker thread did not shut down and close socket after cancelled connect");
    }

    #[tokio::test]
    async fn authorizer_revocation_marks_in_flight_attempted_and_queued_unattempted() {
        struct ToggleAuth {
            allowed: AtomicBool,
            disconnects: AtomicUsize,
        }
        impl PeerAuthorizer for ToggleAuth {
            fn ensure_authorized(&self) -> Result<(), String> {
                if self.allowed.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err("revoked".into())
                }
            }
            fn on_disconnect(&self) {
                self.disconnects.fetch_add(1, Ordering::AcqRel);
            }
        }

        let (addr, _stop) = spawn_stalled_mock_nats();
        let auth = Arc::new(ToggleAuth {
            allowed: AtomicBool::new(true),
            disconnects: AtomicUsize::new(0),
        });
        let mut cfg = PublisherConfig::plain(addr);
        cfg.max_in_flight = 2;
        let opts = PushClientOptions::from_publisher_configs("test-auth", vec![cfg])
            .unwrap()
            .with_authorizer(Some(auth.clone()));
        let push = PushClient::connect(opts).await.expect("connect");

        let in_flight_fut = push
            .submit_slot(
                b"test.subj",
                b"TEST",
                None,
                b"in-flight-1",
                &[],
                Bytes::from_static(b"payload"),
                Duration::from_secs(5),
            )
            .await
            .expect("submit in_flight");

        // Give worker a moment to enqueue onto the stalled socket.
        tokio::time::sleep(Duration::from_millis(40)).await;

        // Revoke authorization while the first ticket is already in flight.
        auth.allowed.store(false, Ordering::Release);

        let err = tokio::time::timeout(Duration::from_secs(2), in_flight_fut)
            .await
            .expect("prompt failure after revocation")
            .expect_err("expected unauthorized error");
        assert!(matches!(err.kind, PushErrorKind::Unauthorized(_)));
        assert!(
            err.was_attempted(),
            "already-enqueued ticket failed by authorization loss must remain attempted/ambiguous"
        );
        assert!(auth.disconnects.load(Ordering::Acquire) >= 1);
        assert!(!push.is_connected());
    }

    #[tokio::test]
    async fn custom_tls_client_config_verifier_runs_on_connect_and_reconnect() {
        use rcgen::{
            BasicConstraints, CertificateParams, CertifiedIssuer, DnType, IsCa, KeyPair, SanType,
        };
        use rustls::client::{
            Resumption, WebPkiServerVerifier,
            danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
        };
        use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
        use rustls::{DigitallySignedStruct, RootCertStore, SignatureScheme};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
        use tokio_rustls::TlsAcceptor;

        #[derive(Debug)]
        struct CountingVerifier {
            inner: Arc<dyn ServerCertVerifier>,
            calls: Arc<AtomicUsize>,
            allow: Arc<AtomicBool>,
        }

        impl ServerCertVerifier for CountingVerifier {
            fn verify_server_cert(
                &self,
                end_entity: &CertificateDer<'_>,
                intermediates: &[CertificateDer<'_>],
                server_name: &ServerName<'_>,
                ocsp: &[u8],
                now: UnixTime,
            ) -> Result<ServerCertVerified, rustls::Error> {
                self.calls.fetch_add(1, Ordering::AcqRel);
                if !self.allow.load(Ordering::Acquire) {
                    return Err(rustls::Error::General(
                        "peer denied by custom verifier".into(),
                    ));
                }
                self.inner
                    .verify_server_cert(end_entity, intermediates, server_name, ocsp, now)
            }
            fn verify_tls12_signature(
                &self,
                message: &[u8],
                cert: &CertificateDer<'_>,
                dss: &DigitallySignedStruct,
            ) -> Result<HandshakeSignatureValid, rustls::Error> {
                self.inner.verify_tls12_signature(message, cert, dss)
            }
            fn verify_tls13_signature(
                &self,
                message: &[u8],
                cert: &CertificateDer<'_>,
                dss: &DigitallySignedStruct,
            ) -> Result<HandshakeSignatureValid, rustls::Error> {
                self.inner.verify_tls13_signature(message, cert, dss)
            }
            fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
                self.inner.supported_verify_schemes()
            }
        }

        let ca_key = KeyPair::generate().unwrap();
        let mut ca_params = CertificateParams::new(Vec::new()).unwrap();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        ca_params
            .distinguished_name
            .push(DnType::CommonName, "synthetic-ca");
        let ca_cert = CertifiedIssuer::self_signed(ca_params, ca_key).unwrap();

        let srv_key = KeyPair::generate().unwrap();
        let mut srv_params = CertificateParams::new(vec!["localhost".to_string()]).unwrap();
        srv_params
            .subject_alt_names
            .push(SanType::IpAddress(std::net::IpAddr::V4(
                std::net::Ipv4Addr::LOCALHOST,
            )));
        let srv_cert = srv_params.signed_by(&srv_key, &ca_cert).unwrap();

        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let srv_key_der = rustls_pemfile::private_key(&mut std::io::Cursor::new(
            srv_key.serialize_pem().as_bytes(),
        ))
        .unwrap()
        .unwrap();
        let srv_tls = rustls::ServerConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![CertificateDer::from(srv_cert.der().as_ref().to_vec())],
                srv_key_der,
            )
            .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(srv_tls));

        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            while let Ok((mut tcp, _)) = listener.accept().await {
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    if tcp
                        .write_all(b"INFO {\"server_id\":\"TLS\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true,\"tls_required\":true}\r\n")
                        .await
                        .is_err()
                    {
                        return;
                    }
                    let Ok(tls) = acceptor.accept(tcp).await else {
                        return;
                    };
                    let mut reader = tokio::io::BufReader::new(tls);
                    let mut line = String::new();
                    while reader.read_line(&mut line).await.unwrap_or(0) > 0 {
                        if line.trim().starts_with("PING") {
                            let _ = reader.get_mut().write_all(b"PONG\r\n").await;
                            let _ = reader.get_mut().flush().await;
                        }
                        line.clear();
                    }
                });
            }
        });

        let mut roots = RootCertStore::empty();
        roots
            .add(CertificateDer::from(ca_cert.der().as_ref().to_vec()))
            .unwrap();
        let base = WebPkiServerVerifier::builder_with_provider(Arc::new(roots), provider.clone())
            .build()
            .unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let allow = Arc::new(AtomicBool::new(false));
        let verifier = Arc::new(CountingVerifier {
            inner: base,
            calls: calls.clone(),
            allow: allow.clone(),
        });
        let mut client_cfg = ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth();
        client_cfg.resumption = Resumption::disabled();
        let client_cfg = Arc::new(client_cfg);

        let mut cfg = PublisherConfig::plain(addr);
        cfg.server_name = Some("localhost".into());
        cfg.tls = Some(TlsConfig::from_client_config(client_cfg, false));
        let opts = PushClientOptions::from_publisher_configs("test-tls-verify", vec![cfg]).unwrap();

        // Denied on initial connect.
        assert!(PushClient::connect(opts.clone()).await.is_err());
        assert_eq!(calls.load(Ordering::Acquire), 1);

        // Allowed on connect, then custom verifier runs again on reconnect.
        allow.store(true, Ordering::Release);
        let push = PushClient::connect(opts).await.expect("connect allowed");
        assert_eq!(calls.load(Ordering::Acquire), 2);

        let mut gen_rx = push.subscribe_generation();
        push.request_reconnect();
        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                let (generation, connected) = *gen_rx.borrow_and_update();
                if generation >= 2 && connected {
                    break;
                }
                gen_rx.changed().await.unwrap();
            }
        })
        .await
        .expect("reconnected with custom verifier");
        assert!(
            calls.load(Ordering::Acquire) >= 3,
            "custom verifier must be invoked again on reconnect"
        );

        drop(push);
        server_task.abort();
    }

    #[tokio::test]
    async fn reconnect_with_in_flight_publish_cancels_publisher_slots() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (hpub_tx, hpub_rx) = std::sync::mpsc::channel::<()>();
        let (hold_tx, hold_rx) = std::sync::mpsc::channel::<()>();

        std::thread::spawn(move || {
            // Connection 1 completes handshake, receives HPUB, and stalls without ACKing.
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
                    } else if line.starts_with("HPUB ") {
                        let _ = hpub_tx.send(());
                        break;
                    }
                    line.clear();
                }
                // Hold connection 1 open off-thread so connection 2 can be accepted immediately.
                std::thread::spawn(move || {
                    let _ = hold_rx.recv();
                    drop(stream);
                });
            }

            // Connection 2 ACKs every HPUB normally.
            if let Ok((mut stream, _)) = listener.accept() {
                let _ = stream.write_all(
                    b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
                );
                let _ = stream.flush();
                let mut reader = BufReader::new(stream.try_clone().expect("clone"));
                let mut sid = String::from("1");
                let mut seq = 0u64;
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 {
                        break;
                    }
                    let parts: Vec<_> = line.split_whitespace().collect();
                    match parts.first().copied() {
                        Some("PING") => {
                            if stream.write_all(b"PONG\r\n").is_err() {
                                break;
                            }
                            let _ = stream.flush();
                        }
                        Some("SUB") => {
                            if let Some(s) = parts.last() {
                                sid = (*s).to_string();
                            }
                        }
                        Some("HPUB") => {
                            let reply = parts[2];
                            let total: usize = parts[4].parse().unwrap_or(0);
                            let mut body = vec![0u8; total + 2];
                            if reader.read_exact(&mut body).is_err() {
                                break;
                            }
                            seq += 1;
                            let ack = format!(r#"{{"stream":"TEST","seq":{seq}}}"#);
                            let msg = format!("MSG {reply} {sid} {}\r\n{ack}\r\n", ack.len());
                            if stream.write_all(msg.as_bytes()).is_err() {
                                break;
                            }
                            let _ = stream.flush();
                        }
                        _ => {}
                    }
                }
            }
        });

        let mut cfg = PublisherConfig::plain(addr);
        cfg.max_in_flight = 1;
        cfg.ack_timeout = Duration::from_secs(5);
        let opts =
            PushClientOptions::from_publisher_configs("test-slot-reclaim", vec![cfg]).unwrap();
        let push = PushClient::connect(opts).await.expect("connect");

        let stalled = push
            .submit_slot(
                b"test.subj",
                b"TEST",
                None,
                b"stalled-1",
                &[],
                Bytes::from_static(b"payload"),
                Duration::from_secs(5),
            )
            .await
            .expect("submit stalled");

        hpub_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("first HPUB reached mock broker");

        let mut gen_rx = push.subscribe_generation();
        push.request_reconnect();

        let err = tokio::time::timeout(Duration::from_secs(2), stalled)
            .await
            .expect("stalled publish did not fail on reconnect")
            .expect_err("expected disconnect error");
        assert_eq!(err.kind, PushErrorKind::Disconnected);
        assert!(err.was_attempted());

        tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                let (generation, connected) = *gen_rx.borrow_and_update();
                if generation >= 2 && connected {
                    break;
                }
                gen_rx.changed().await.expect("state channel");
            }
        })
        .await
        .expect("reconnected to generation 2");

        // capacity (1) + 2 publishes must all succeed without zombie QueueFull/Timeout slots.
        for i in 0..3u64 {
            let id = format!("after-{i}");
            let ack = push
                .publish(
                    b"test.subj",
                    b"TEST",
                    None,
                    id.as_bytes(),
                    &[],
                    Bytes::from_static(b"ok"),
                    Duration::from_secs(2),
                )
                .await
                .unwrap_or_else(|e| panic!("post-reconnect publish {i} failed: {e}"));
            assert_eq!(ack.sequence, i + 1);
        }

        drop(hold_tx);
    }
}

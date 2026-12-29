// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Dedicated `current_thread` + `LocalSet` bridge owning a `!Send`
//! [`jetstream_push::Publisher`] with zero-allocation bounded slot submission.

use std::{
    collections::VecDeque,
    future::Future,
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

use anyhow::{Context as _, Result};
use bytes::Bytes;
use jetstream_push::{
    AuthConfig, ConfirmedAck, PublishError, PublishTicket, Publisher, PublisherConfig, TlsConfig,
};
use log::{debug, warn};
use tokio::sync::{Notify, watch};

pub const MAX_INLINE_HEADERS: usize = 4;
const DEFAULT_MAX_IN_FLIGHT: usize = 256;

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

#[derive(Clone, Debug)]
pub enum PushError {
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

impl std::fmt::Display for PushError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::PayloadTooLarge => f.write_str("payload exceeds maximum allowed size"),
            Self::InvalidInput(field) => write!(f, "invalid input: {field}"),
            Self::NoResponders => f.write_str("no responders available for publish subject"),
            Self::BrokerError {
                code,
                err_code,
                description,
            } => write!(
                f,
                "broker rejected publish ({code}/{err_code}): {description}"
            ),
            Self::UnexpectedAck => f.write_str("unexpected or mismatched PubAck"),
            Self::Timeout => f.write_str("timed out waiting for broker PubAck"),
            Self::Disconnected => f.write_str("disconnected from NATS server"),
            Self::Unauthorized(reason) => write!(f, "NATS cert policy unauthorized: {reason}"),
            Self::Protocol(msg) => write!(f, "protocol error: {msg}"),
            Self::Io(msg) => write!(f, "I/O error: {msg}"),
        }
    }
}

impl std::error::Error for PushError {}

impl PushError {
    fn from_publish_error(err: PublishError) -> Self {
        match err {
            PublishError::QueueFull => Self::Timeout,
            PublishError::PayloadTooLarge => Self::PayloadTooLarge,
            PublishError::InvalidInput(s) => Self::InvalidInput(s),
            PublishError::NoResponders => Self::NoResponders,
            PublishError::BrokerError {
                code,
                err_code,
                description,
            } => Self::BrokerError {
                code,
                err_code,
                description,
            },
            PublishError::UnexpectedAck => Self::UnexpectedAck,
            PublishError::Timeout => Self::Timeout,
            PublishError::Disconnected => Self::Disconnected,
            PublishError::Io(e) => Self::Io(e.to_string()),
            PublishError::Protocol(s) => Self::Protocol(s),
        }
    }
}

pub struct PublishRequest {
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
    pub fn new(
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
    Done(std::result::Result<ConfirmedAck, PushError>),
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
    reconnect_tx: watch::Sender<u64>,
    _reconnect_rx: watch::Receiver<u64>,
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
        let (reconnect_tx, reconnect_rx) = watch::channel(0u64);
        let (state_tx, state_rx) = watch::channel((0u64, false));
        Self {
            slots,
            free: Mutex::new(free),
            slot_avail: Notify::new(),
            queue: Mutex::new(VecDeque::with_capacity(cap)),
            wake: WorkerWake::new(),
            reconnect_requested: AtomicBool::new(false),
            reconnect_tx,
            _reconnect_rx: reconnect_rx,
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
        result: std::result::Result<ConfirmedAck, PushError>,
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
    type Output = std::result::Result<ConfirmedAck, PushError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let res = {
            let mut state = self.shared.slots[self.slot_idx]
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if state.generation != self.generation {
                Some(Err(PushError::Disconnected))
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
                        Some(Err(PushError::Disconnected))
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
    thread: Mutex<Option<JoinHandle<()>>>,
}

impl Drop for PushClientInner {
    fn drop(&mut self) {
        self.shared.shutdown.store(true, Ordering::Release);
        self.shared.wake.wake();
        if let Some(handle) = self.thread.lock().unwrap_or_else(|e| e.into_inner()).take() {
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

    pub fn subscribe_generation(&self) -> watch::Receiver<(u64, bool)> {
        self.inner.shared.state_tx.subscribe()
    }

    pub fn request_reconnect(&self) {
        self.inner
            .shared
            .reconnect_requested
            .store(true, Ordering::Release);
        self.inner
            .shared
            .reconnect_tx
            .send_modify(|n| *n = n.wrapping_add(1));
        self.inner.shared.wake.wake();
    }

    pub async fn connect(
        configs: Vec<PublisherConfig>,
        cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
    ) -> Result<Self> {
        anyhow::ensure!(!configs.is_empty(), "at least one NATS endpoint required");
        let capacity = configs[0].max_in_flight.max(1);
        let shared = Arc::new(Shared::new(capacity));
        let worker_shared = Arc::clone(&shared);
        let (init_tx, init_rx) = tokio::sync::oneshot::channel::<Result<()>>();

        let thread = std::thread::Builder::new()
            .name("flow-js-push".to_owned())
            .spawn(move || {
                let rt = match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(rt) => rt,
                    Err(e) => {
                        let _ = init_tx.send(Err(anyhow::anyhow!(
                            "failed to build jetstream-push current_thread runtime: {e}"
                        )));
                        worker_shared.closed.store(true, Ordering::Release);
                        return;
                    }
                };
                let local = tokio::task::LocalSet::new();
                local.block_on(&rt, async move {
                    let initial = match connect_any(&configs).await {
                        Ok(pub_) => {
                            let _ = worker_shared.state_tx.send((1, true));
                            let _ = init_tx.send(Ok(()));
                            pub_
                        }
                        Err(e) => {
                            let _ = init_tx.send(Err(e));
                            worker_shared.closed.store(true, Ordering::Release);
                            return;
                        }
                    };
                    run_worker(worker_shared, configs, cert_policy, initial).await;
                });
            })
            .context("failed to spawn jetstream-push I/O thread")?;

        init_rx
            .await
            .map_err(|_| anyhow::anyhow!("jetstream-push I/O thread exited during startup"))??;

        Ok(Self {
            inner: Arc::new(PushClientInner {
                shared,
                thread: Mutex::new(Some(thread)),
            }),
        })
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
    ) -> std::result::Result<SlotFuture, PushError> {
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
                return Err(PushError::Disconnected);
            }
            if let Some(idx) = shared.free.lock().unwrap_or_else(|e| e.into_inner()).pop() {
                break idx;
            }
            shared.slot_avail.notified().await;
        };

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

        let deadline = tokio::time::Instant::now() + timeout;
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

    #[allow(dead_code, clippy::too_many_arguments)]
    pub async fn publish(
        &self,
        subject: &[u8],
        expected_stream: &[u8],
        expected_domain: Option<&[u8]>,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
        timeout: Duration,
    ) -> std::result::Result<ConfirmedAck, PushError> {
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

struct ActiveTicket {
    slot_idx: usize,
    generation: u64,
    ticket: PublishTicket,
    deadline: tokio::time::Instant,
}

async fn connect_any(configs: &[PublisherConfig]) -> Result<Publisher> {
    let mut last_err = None;
    for cfg in configs {
        match Publisher::connect(cfg.clone()).await {
            Ok(p) => return Ok(p),
            Err(e) => last_err = Some(e),
        }
    }
    Err(last_err
        .map(anyhow::Error::from)
        .unwrap_or_else(|| anyhow::anyhow!("no NATS publisher endpoints configured")))
}

async fn run_worker(
    shared: Arc<Shared>,
    configs: Vec<PublisherConfig>,
    cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
    initial: Publisher,
) {
    let capacity = shared.slots.len();
    let mut in_flight: Box<[Option<ActiveTicket>]> = (0..capacity)
        .map(|_| None)
        .collect::<Vec<_>>()
        .into_boxed_slice();
    let mut active_indices: Vec<usize> = Vec::with_capacity(capacity);
    let mut pending_cmd: Option<QueuedPublish> = None;
    let mut pending_cmd_needed: usize = 0;
    let mut publisher: Option<Publisher> = Some(initial);
    let mut push_gen: u64 = 1;
    let mut reconnect_rx = shared.reconnect_tx.subscribe();
    let sleep = tokio::time::sleep(Duration::from_secs(3600));
    tokio::pin!(sleep);

    loop {
        if let Some(guard) = &cert_policy
            && let Err(reason) = guard.ensure_authorized()
        {
            let msg = reason.to_string();
            fail_all_pending(
                &shared,
                &mut in_flight,
                &mut active_indices,
                &mut pending_cmd,
                || PushError::Unauthorized(msg.clone()),
            );
            publisher = None;
            let _ = shared.state_tx.send((push_gen, false));
            if shared.shutdown.load(Ordering::Acquire) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
            continue;
        }

        if publisher.is_none() {
            let _ = shared.state_tx.send((push_gen, false));
            if shared.shutdown.load(Ordering::Acquire) {
                break;
            }
            match connect_any(&configs).await {
                Ok(p) => {
                    publisher = Some(p);
                    push_gen = push_gen.wrapping_add(1).max(1);
                    let _ = shared.state_tx.send((push_gen, true));
                }
                Err(err) => {
                    warn!("jetstream-push reconnect failed: {err:#}");
                    fail_queued(&shared, &mut pending_cmd, || PushError::Disconnected);
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    continue;
                }
            }
        }

        let pub_ref = publisher.as_ref().expect("publisher connected");
        let mut needs_reconnect = false;
        let mut wait_capacity_bytes: Option<usize> = None;

        std::future::poll_fn(|cx| {
            shared.wake.register(cx.waker());
            let _ = shared.wake.take_pending();

            if shared.reconnect_requested.swap(false, Ordering::AcqRel) {
                let _ = reconnect_rx.borrow_and_update();
                pub_ref.release_idle();
                needs_reconnect = true;
                return Poll::Ready(());
            }

            if let Some(guard) = &cert_policy
                && let Err(reason) = guard.ensure_authorized()
            {
                let msg = reason.to_string();
                fail_all_pending(
                    &shared,
                    &mut in_flight,
                    &mut active_indices,
                    &mut pending_cmd,
                    || PushError::Unauthorized(msg.clone()),
                );
                needs_reconnect = true;
                return Poll::Ready(());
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
                        if matches!(err, PublishError::Disconnected | PublishError::Io(_)) {
                            needs_reconnect = true;
                        }
                        shared.complete_slot(
                            active.slot_idx,
                            active.generation,
                            Err(PushError::from_publish_error(err)),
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
                    shared.complete_slot(cmd.slot_idx, cmd.generation, Err(PushError::Timeout));
                    continue;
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

                let enqueue_res = pub_ref.enqueue_with_headers(
                    cmd.req.subject.as_slice(),
                    cmd.req.expected_stream.as_slice(),
                    cmd.req.expected_domain.as_ref().map(SmallBytes::as_slice),
                    cmd.req.msg_id.as_slice(),
                    hdr_slice,
                    cmd.req.payload.clone(),
                );
                let queue_full_needed = if matches!(enqueue_res, Err(PublishError::QueueFull)) {
                    let inline_payload =
                        if cmd.req.payload.len() <= jetstream_push::INLINE_PAYLOAD_LIMIT {
                            cmd.req.payload.len()
                        } else {
                            0
                        };
                    Some(
                        inline_payload
                            + pub_ref.header_overhead_bound_with_headers(
                                cmd.req.subject.as_slice().len(),
                                cmd.req.expected_stream.as_slice().len(),
                                cmd.req.msg_id.as_slice().len(),
                                hdr_slice,
                            ),
                    )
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
                                if matches!(err, PublishError::Disconnected | PublishError::Io(_)) {
                                    needs_reconnect = true;
                                }
                                shared.complete_slot(
                                    slot_idx,
                                    generation,
                                    Err(PushError::from_publish_error(err)),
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
                    Err(err @ (PublishError::Disconnected | PublishError::Io(_))) => {
                        needs_reconnect = true;
                        shared.complete_slot(
                            cmd.slot_idx,
                            cmd.generation,
                            Err(PushError::from_publish_error(err)),
                        );
                        break;
                    }
                    Err(err) => {
                        shared.complete_slot(
                            cmd.slot_idx,
                            cmd.generation,
                            Err(PushError::from_publish_error(err)),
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
                        Err(PushError::Timeout),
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

            if let Some(cmd) = pending_cmd.as_ref() {
                if shared.is_cancelled(cmd.slot_idx, cmd.generation) {
                    pending_cmd = None;
                } else if now >= cmd.deadline {
                    let cmd = pending_cmd.take().unwrap();
                    shared.complete_slot(cmd.slot_idx, cmd.generation, Err(PushError::Timeout));
                } else {
                    earliest = Some(match earliest {
                        Some(prev) => prev.min(cmd.deadline),
                        None => cmd.deadline,
                    });
                }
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

            let wake_at = match (earliest, cert_policy.is_some()) {
                (Some(dl), true) => dl.min(now + Duration::from_millis(250)),
                (Some(dl), false) => dl,
                (None, true) => now + Duration::from_millis(250),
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
            let mut wait_res = Ok(());
            if shared.reconnect_requested.swap(false, Ordering::AcqRel) {
                let _ = reconnect_rx.borrow_and_update();
                needs_reconnect = true;
            } else if let Some(dl) = pending_cmd.as_ref().map(|c| c.deadline) {
                sleep.as_mut().reset(dl);
                tokio::select! {
                    biased;
                    _ = reconnect_rx.changed() => {
                        if shared.reconnect_requested.swap(false, Ordering::AcqRel) {
                            let _ = reconnect_rx.borrow_and_update();
                        }
                        needs_reconnect = true;
                    }
                    res = pub_ref.wait_capacity(needed) => {
                        wait_res = res;
                    }
                    () = &mut sleep => {
                        wait_res = Err(PublishError::Timeout);
                    }
                }
            } else {
                tokio::select! {
                    biased;
                    _ = reconnect_rx.changed() => {
                        if shared.reconnect_requested.swap(false, Ordering::AcqRel) {
                            let _ = reconnect_rx.borrow_and_update();
                        }
                        needs_reconnect = true;
                    }
                    res = pub_ref.wait_capacity(needed) => {
                        wait_res = res;
                    }
                }
            }
            if !needs_reconnect && let Err(err) = wait_res {
                if matches!(err, PublishError::Disconnected | PublishError::Io(_)) {
                    needs_reconnect = true;
                } else if let Some(cmd) = pending_cmd.take() {
                    shared.complete_slot(
                        cmd.slot_idx,
                        cmd.generation,
                        Err(PushError::from_publish_error(err)),
                    );
                }
            }
            if !needs_reconnect {
                continue;
            }
        }

        if needs_reconnect {
            let _ = shared.state_tx.send((push_gen, false));
            fail_all_pending(
                &shared,
                &mut in_flight,
                &mut active_indices,
                &mut pending_cmd,
                || PushError::Disconnected,
            );
            if let Some(pub_existing) = publisher.as_ref() {
                match pub_existing.reconnect().await {
                    Ok(_) => {
                        push_gen = push_gen.wrapping_add(1).max(1);
                        let _ = shared.state_tx.send((push_gen, true));
                        debug!("jetstream-push reconnected (generation {push_gen})");
                        continue;
                    }
                    Err(e) => {
                        warn!("jetstream-push reconnect failed: {e}");
                        publisher = None;
                    }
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

    fail_all_pending(
        &shared,
        &mut in_flight,
        &mut active_indices,
        &mut pending_cmd,
        || PushError::Disconnected,
    );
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

fn fail_all_pending(
    shared: &Shared,
    in_flight: &mut [Option<ActiveTicket>],
    active_indices: &mut Vec<usize>,
    pending_cmd: &mut Option<QueuedPublish>,
    make_err: impl Fn() -> PushError,
) {
    for idx in active_indices.drain(..) {
        if let Some(active) = in_flight[idx].take() {
            shared.complete_slot(active.slot_idx, active.generation, Err(make_err()));
        }
    }
    fail_queued(shared, pending_cmd, make_err);
}

fn parse_nats_creds(contents: &str) -> Result<AuthConfig> {
    let jwt = extract_creds_block(
        contents,
        "-----BEGIN NATS USER JWT-----",
        "------END NATS USER JWT------",
    )
    .context("missing NATS USER JWT block in creds file")?;
    let seed = extract_creds_block(
        contents,
        "-----BEGIN USER NKEY SEED-----",
        "------END USER NKEY SEED------",
    )
    .context("missing USER NKEY SEED block in creds file")?;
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

pub async fn resolve_publisher_configs(
    nats_url: &str,
    creds_file: Option<&Path>,
    ca_path: Option<&Path>,
    client_cert_path: Option<&Path>,
    client_key_path: Option<&Path>,
    ack_timeout: Duration,
) -> Result<Vec<PublisherConfig>> {
    let base_auth = if let Some(path) = creds_file {
        let raw = std::fs::read_to_string(path)
            .with_context(|| format!("failed reading NATS creds file {}", path.display()))?;
        parse_nats_creds(&raw)?
    } else {
        AuthConfig::None
    };

    let ca_pem = match ca_path {
        Some(path) => Some(
            std::fs::read(path)
                .with_context(|| format!("failed reading NATS CA file {}", path.display()))?,
        ),
        None => None,
    };
    let (client_cert_pem, client_key_pem) =
        match (client_cert_path, client_key_path) {
            (Some(cert), Some(key)) => (
                Some(std::fs::read(cert).with_context(|| {
                    format!("failed reading NATS client cert {}", cert.display())
                })?),
                Some(std::fs::read(key).with_context(|| {
                    format!("failed reading NATS client key {}", key.display())
                })?),
            ),
            _ => (None, None),
        };

    let mut configs = Vec::new();
    for raw_entry in nats_url.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let (scheme_tls, rest) = if let Some(s) = raw_entry.strip_prefix("tls://") {
            (true, s)
        } else if let Some(s) = raw_entry.strip_prefix("nats://") {
            (false, s)
        } else if raw_entry.contains("://") {
            anyhow::bail!("unsupported NATS URL scheme in {raw_entry:?}");
        } else {
            (false, raw_entry)
        };

        let host_port = if rest.contains('@') {
            anyhow::bail!(
                "URL userinfo/token auth is unsupported by jetstream-push; use creds_file or mTLS"
            );
        } else {
            rest
        };
        let host_port = host_port.trim_end_matches('/');
        let (host, port) = split_host_port(host_port)?;

        let want_tls = scheme_tls
            || ca_pem.is_some()
            || (client_cert_pem.is_some() && client_key_pem.is_some());

        let tls = if want_tls {
            let ca = ca_pem.clone().ok_or_else(|| {
                anyhow::anyhow!(
                    "NATS TLS is enabled for {raw_entry:?} but no CA certificate path was configured"
                )
            })?;
            Some(TlsConfig {
                ca_pem: ca,
                client_cert_pem: client_cert_pem.clone(),
                client_key_pem: client_key_pem.clone(),
                tls_first: false,
            })
        } else {
            None
        };

        let addrs: Vec<_> = tokio::net::lookup_host((host, port))
            .await
            .with_context(|| format!("failed resolving NATS endpoint {host}:{port}"))?
            .collect();
        if addrs.is_empty() {
            anyhow::bail!("NATS endpoint {host}:{port} resolved to zero addresses");
        }
        for addr in addrs {
            let mut cfg = PublisherConfig::plain(addr);
            cfg.server_name = Some(host.to_owned());
            cfg.tls = tls.clone();
            cfg.auth = base_auth.clone();
            cfg.max_in_flight = DEFAULT_MAX_IN_FLIGHT;
            cfg.ack_timeout = ack_timeout.max(Duration::from_millis(50));
            configs.push(cfg);
        }
    }

    anyhow::ensure!(
        !configs.is_empty(),
        "no NATS endpoints found in nats_url {nats_url:?}"
    );
    Ok(configs)
}

fn split_host_port(input: &str) -> Result<(&str, u16)> {
    if let Some(after_bracket) = input.strip_prefix('[') {
        let end = after_bracket
            .find(']')
            .ok_or_else(|| anyhow::anyhow!("invalid IPv6 NATS endpoint {input:?}"))?;
        let host = &after_bracket[..end];
        let rest = &after_bracket[end + 1..];
        let port = if let Some(p) = rest.strip_prefix(':') {
            p.parse::<u16>()
                .with_context(|| format!("invalid port in NATS endpoint {input:?}"))?
        } else if rest.is_empty() {
            4222
        } else {
            anyhow::bail!("invalid IPv6 NATS endpoint {input:?}");
        };
        return Ok((host, port));
    }
    match input.rsplit_once(':') {
        Some((host, port_str)) if !host.contains(':') => {
            let port = port_str
                .parse::<u16>()
                .with_context(|| format!("invalid port in NATS endpoint {input:?}"))?;
            Ok((host, port))
        }
        _ => Ok((input, 4222)),
    }
}

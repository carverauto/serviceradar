// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Bounded, worker-local OCSF publication on the existing JetStream connection.

use super::*;
use crate::ocsf::{MAX_EVENT_BYTES, OCSF_EVENT_SUBJECT};
use bytes::Bytes;
use jetstream_push::{ConfirmedAck, INLINE_PAYLOAD_LIMIT, PublishError, slots::MAX_META_LEN};
use tokio::time::{Instant as Deadline, timeout_at};
use tokio_stream::wrappers::ReceiverStream;
use uuid::Uuid;

const WINDOW: usize = 8;
const QUEUE: usize = 24;
const ATTEMPTS: usize = 3;
const ATTEMPT_TIMEOUT: Duration = Duration::from_secs(1);
const DELIVERY_TIMEOUT: Duration = Duration::from_secs(4);

pub(super) fn validate_route(config: &DaemonConfig) -> Result<()> {
    for token in std::iter::once(config.events_stream.as_str()).chain(config.nats_domain.as_deref())
    {
        ensure!(
            (1..=MAX_META_LEN).contains(&token.len())
                && token
                    .bytes()
                    .all(|b| b.is_ascii_graphic() && !b".*>/\\".contains(&b)),
            "invalid gNMI JetStream event stream or domain"
        );
    }
    Ok(())
}

#[derive(Clone)]
pub(super) struct WorkerNats {
    pub(super) control: async_nats::Client,
    pub(super) events: EventOutput,
}

struct Frame {
    id: Uuid,
    payload: Vec<u8>,
    deadline: Deadline,
}

struct BufferPool {
    buffers: RefCell<Vec<Vec<u8>>>,
    limit: usize,
}

impl BufferPool {
    fn new(limit: usize) -> Self {
        Self {
            buffers: RefCell::new(Vec::with_capacity(limit)),
            limit,
        }
    }

    fn take(&self) -> Vec<u8> {
        self.buffers.borrow_mut().pop().unwrap_or_else(|| {
            Vec::with_capacity(if self.limit == 0 { 0 } else { MAX_EVENT_BYTES })
        })
    }

    fn put(&self, mut buf: Vec<u8>) {
        if self.limit == 0 || buf.capacity() == 0 {
            return;
        }
        buf.clear();
        let mut pool = self.buffers.borrow_mut();
        if pool.len() < self.limit {
            pool.push(buf);
        }
    }
}

impl Frame {
    fn encode(
        pool: &BufferPool,
        id_gen: &RefCell<OcsfIdGenerator>,
        build: impl FnOnce(&mut Vec<u8>, &mut OcsfIdGenerator) -> Result<Uuid>,
    ) -> Result<Self> {
        let mut payload = pool.take();
        payload.clear();
        let result = {
            let mut guard = id_gen.borrow_mut();
            build(&mut payload, &mut guard)
        }
        .and_then(|id| {
            ensure!(
                !payload.is_empty() && payload.len() <= MAX_EVENT_BYTES,
                "invalid gNMI OCSF event size"
            );
            Ok(id)
        });
        match result {
            Ok(id) => Ok(Self {
                id,
                payload,
                deadline: Deadline::now() + DELIVERY_TIMEOUT,
            }),
            Err(err) => {
                pool.put(payload);
                Err(err)
            }
        }
    }
}

// Only the worker's LocalSet can access these buffers. At most QUEUE + WINDOW
// frames (2 MiB of encoded data) can be queued or waiting for an ACK.
#[derive(Clone)]
pub(super) struct EventOutput {
    tx: mpsc::Sender<Frame>,
    buffers: Rc<BufferPool>,
    id_gen: Rc<RefCell<OcsfIdGenerator>>,
}

impl EventOutput {
    pub(super) fn start(
        config: &DaemonConfig,
        publisher: Publisher,
    ) -> (Self, JoinHandle<Result<()>>) {
        let (tx, rx) = mpsc::channel::<Frame>(QUEUE);
        let buffers = Rc::new(BufferPool::new(QUEUE + WINDOW));
        let output = Self {
            tx,
            buffers: buffers.clone(),
            id_gen: Rc::new(RefCell::new(OcsfIdGenerator::new())),
        };
        let stream = config.events_stream.clone();
        let domain = config.nats_domain.clone();
        let driver = tokio::task::spawn_local(async move {
            ReceiverStream::new(rx).for_each_concurrent(WINDOW, |mut frame| async {
                let result = deliver(Link::Worker(&publisher), &stream, domain.as_deref(), &mut frame).await;
                match result {
                    Ok(ack) => debug!(id = %frame.id, sequence = ack.sequence, duplicate = ack.duplicate, "gNMI event acknowledged"),
                    Err(err) => error!(id = %frame.id, error = %format!("{err:#}"), "gNMI event delivery failed"),
                }
                buffers.put(frame.payload);
            }).await;
            Ok(())
        });
        (output, driver)
    }

    pub(super) fn emit(
        &self,
        build: impl FnOnce(&mut Vec<u8>, &mut OcsfIdGenerator) -> Result<Uuid>,
    ) {
        if let Err(err) = enqueue(&self.tx, &self.buffers, &self.id_gen, build) {
            error!(error = %format!("{err:#}"), "gNMI event refused before submission");
        }
    }
}

// Reserve before encoding: never wait for queue space on a subscription's
// metric, credential or lease processing path.
fn enqueue(
    tx: &mpsc::Sender<Frame>,
    buffers: &BufferPool,
    id_gen: &RefCell<OcsfIdGenerator>,
    build: impl FnOnce(&mut Vec<u8>, &mut OcsfIdGenerator) -> Result<Uuid>,
) -> Result<()> {
    let permit = tx
        .try_reserve()
        .context("gNMI event queue full or closed")?;
    permit.send(Frame::encode(buffers, id_gen, build)?);
    Ok(())
}

pub(super) async fn drain(
    mut driver: JoinHandle<Result<()>>,
    deadline: Instant,
    pending: &str,
) -> Result<()> {
    match timeout_at(deadline.into(), &mut driver).await {
        Ok(Ok(result)) => result,
        Ok(Err(err)) => Err(err).with_context(|| format!("{pending} task exited unexpectedly")),
        Err(_) => {
            driver.abort();
            let _ = driver.await;
            anyhow::bail!("{pending} still pending at shutdown")
        }
    }
}

fn transient(err: &PublishError) -> bool {
    matches!(
        err,
        PublishError::QueueFull
            | PublishError::Timeout
            | PublishError::Disconnected
            | PublishError::Io(_)
            | PublishError::NoResponders
            | PublishError::BrokerError { code: 503, .. }
    )
}

// The control responder has no metrics worker. Share its one lazy connection
// across all outstanding probes, including the TLS handshake on a cold start.
// Only a failed connection is retired. A stale failure cannot retire its replacement.
pub(super) struct ProbeLink<'a> {
    endpoint: &'a ValidatedNatsEndpoint,
    cache: tokio::sync::Mutex<Option<Rc<Publisher>>>,
    buffers: BufferPool,
    id_gen: RefCell<OcsfIdGenerator>,
}

impl<'a> ProbeLink<'a> {
    pub(super) fn new(endpoint: &'a ValidatedNatsEndpoint) -> Self {
        Self::with_buffers(endpoint, 0)
    }

    pub(super) fn pooled(endpoint: &'a ValidatedNatsEndpoint) -> Self {
        Self::with_buffers(endpoint, WINDOW)
    }

    fn with_buffers(endpoint: &'a ValidatedNatsEndpoint, limit: usize) -> Self {
        Self {
            endpoint,
            cache: tokio::sync::Mutex::new(None),
            buffers: BufferPool::new(limit),
            id_gen: RefCell::new(OcsfIdGenerator::new()),
        }
    }

    async fn acquire(&self) -> Result<Rc<Publisher>> {
        let mut cache = self.cache.lock().await;
        if let Some(current) = &*cache {
            return Ok(current.clone());
        }
        let current = Rc::new(try_connect_publisher(self.endpoint).await?);
        *cache = Some(current.clone());
        Ok(current)
    }

    fn disconnected(&self, old: &Rc<Publisher>) {
        // A locked cache is already empty and reconnecting.
        if let Ok(mut cache) = self.cache.try_lock()
            && cache
                .as_ref()
                .is_some_and(|current| Rc::ptr_eq(current, old))
        {
            *cache = None;
        }
    }

    pub(super) async fn drive_idle(&self) {
        let current = self.cache.lock().await.clone();
        if let Some(current) = current {
            if let Err(err) = current.drive_idle().await {
                self.disconnected(&current);
                debug!(error = %err, "probe scan publisher disconnected");
            }
        } else {
            // Completion of the first probe restarts the responder's select.
            std::future::pending().await
        }
    }
}

enum Link<'a> {
    Worker(&'a Publisher),
    Probe(&'a ProbeLink<'a>),
}

// The publisher validates the expected stream and optional domain. Every
// retry carries the same bytes and UUID, including after an ambiguous timeout.
async fn deliver(
    link: Link<'_>,
    stream: &str,
    domain: Option<&str>,
    frame: &mut Frame,
) -> Result<ConfirmedAck> {
    let large = (frame.payload.len() > INLINE_PAYLOAD_LIMIT)
        .then(|| Bytes::from(std::mem::take(&mut frame.payload)));
    let result = publish_with_retries(link, stream, domain, frame, large.as_ref()).await;
    // A timed-out write may still own the underlying buffer. Don't force a
    // copy to get it back. Completed writes can return it to the local pool.
    if let Some(bytes) = large
        && bytes.is_unique()
    {
        frame.payload = bytes.into();
    }
    result
}

async fn publish_with_retries(
    link: Link<'_>,
    stream: &str,
    domain: Option<&str>,
    frame: &Frame,
    large: Option<&Bytes>,
) -> Result<ConfirmedAck> {
    let mut text = Uuid::encode_buffer();
    let id = frame.id.hyphenated().encode_lower(&mut text).as_bytes();
    let subject = OCSF_EVENT_SUBJECT.as_bytes();
    let stream = stream.as_bytes();
    let domain = domain.map(str::as_bytes);
    for attempt in 1..=ATTEMPTS {
        let now = Deadline::now();
        ensure!(now < frame.deadline, "gNMI event delivery deadline expired");
        let deadline = frame.deadline.min(now + ATTEMPT_TIMEOUT);
        let result = timeout_at(deadline, async {
            let (current, probe) = match &link {
                Link::Worker(p) => ((*p).clone(), None),
                Link::Probe(p) => {
                    let cached = p.acquire().await?;
                    ((*cached).clone(), Some((*p, cached)))
                }
            };
            let ack = if let Some(body) = large {
                current
                    .publish(subject, stream, domain, id, body.clone())
                    .await
            } else {
                current
                    .publish_slice(subject, stream, domain, id, &frame.payload)
                    .await
            };
            if matches!(ack, Err(PublishError::Disconnected | PublishError::Io(_)))
                && let Some((source, cached)) = &probe
            {
                source.disconnected(cached);
            }
            let ack = ack?;
            if ack.sequence == 0 {
                return Err(PublishError::UnexpectedAck.into());
            }
            Ok::<_, anyhow::Error>(ack)
        })
        .await
        .unwrap_or_else(|_| Err(PublishError::Timeout.into()));
        let err = match result {
            Ok(ack) => return Ok(ack),
            Err(err) => err,
        };
        let retryable =
            err.downcast_ref::<PublishError>().is_some_and(transient) || err.is::<std::io::Error>();
        if !retryable || attempt == ATTEMPTS {
            return Err(err).context("JetStream did not confirm the gNMI event");
        }
        let backoff = Duration::from_millis(50 << (attempt - 1));
        tokio::time::sleep_until((Deadline::now() + backoff).min(frame.deadline)).await;
    }
    unreachable!("at least one publish attempt")
}

pub(super) async fn publish_probe(
    link: &ProbeLink<'_>,
    config: &DaemonConfig,
    req: &ProbeRequest,
    report: &CapabilitiesReport,
) -> Result<ConfirmedAck> {
    let mut frame = Frame::encode(&link.buffers, &link.id_gen, |out, id_gen| {
        build_capabilities_probe_event_with_id_gen(
            out,
            id_gen,
            &config.pool_id,
            &config.replica_id,
            req.device_uid.as_deref(),
            report,
        )
    })?;
    let result = deliver(
        Link::Probe(link),
        &config.events_stream,
        config.nats_domain.as_deref(),
        &mut frame,
    )
    .await;
    link.buffers.put(frame.payload);
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_queue_refuses_before_encoding_and_recovers_credit() -> Result<()> {
        let (tx, mut rx) = mpsc::channel(QUEUE);
        let buffers = BufferPool::new(QUEUE + WINDOW);
        let id_gen = RefCell::new(OcsfIdGenerator::from_seed(42));
        buffers.put(Vec::with_capacity(1024));
        for i in 1..=QUEUE {
            enqueue(&tx, &buffers, &id_gen, |out, _| {
                out.push(i as u8);
                Ok(Uuid::from_u128(i as u128))
            })?;
        }
        assert_eq!(tx.capacity(), 0);
        assert!(enqueue(&tx, &buffers, &id_gen, |_, _| panic!("encoded while full")).is_err());
        let first = rx.try_recv()?;
        assert_eq!(first.payload, [1]);
        assert_eq!(first.id.as_u128(), 1);
        assert_eq!(first.payload.capacity(), 1024);
        buffers.put(first.payload);
        assert!(
            enqueue(&tx, &buffers, &id_gen, |out, _| {
                assert!(out.is_empty());
                out.resize(MAX_EVENT_BYTES + 1, 0);
                Ok(Uuid::nil())
            })
            .is_err()
        );
        assert!(enqueue(&tx, &buffers, &id_gen, |_, _| Ok(Uuid::nil())).is_err());
        assert!(
            enqueue(&tx, &buffers, &id_gen, |_, _| {
                anyhow::bail!("encoder failed")
            })
            .is_err()
        );
        assert_eq!(tx.capacity(), 1);
        enqueue(&tx, &buffers, &id_gen, |out, _| {
            assert!(out.capacity() >= 1024);
            out.resize(MAX_EVENT_BYTES, 7);
            Ok(Uuid::from_u128(99))
        })?;
        assert_eq!(tx.capacity(), 0);
        drop(rx);
        assert!(
            enqueue(&tx, &buffers, &id_gen, |_, _| panic!(
                "encoded after shutdown"
            ))
            .is_err()
        );
        Ok(())
    }

    #[test]
    fn event_queue_emits_strictly_monotonic_uuidv7_within_same_ms() -> Result<()> {
        let (tx, mut rx) = mpsc::channel(QUEUE);
        let buffers = BufferPool::new(QUEUE);
        let id_gen = RefCell::new(OcsfIdGenerator::from_seed(99));
        for state in ["DOWN", "UP", "DOWN", "UP"] {
            enqueue(&tx, &buffers, &id_gen, |out, id_gen| {
                notification_from_attrs(
                    out,
                    id_gen,
                    "pool",
                    "rep",
                    "dev",
                    None,
                    crate::config::OnChangeEventKind::InterfaceOperStatus,
                    1_800_000_000_000_000_000,
                    state,
                    std::iter::empty(),
                )
            })?;
        }
        let mut prev = Uuid::nil();
        for _ in 0..4 {
            let frame = rx.try_recv()?;
            assert_eq!(frame.id.get_version_num(), 7);
            assert!(frame.id > prev);
            prev = frame.id;
        }
        Ok(())
    }

    #[test]
    fn probe_buffer_pool_reuses_up_to_window_and_unpooled_retains_none() -> Result<()> {
        let cfg = DaemonConfig::default();
        let endpoint = ValidatedNatsEndpoint::parse(&cfg)?;

        let unpooled = ProbeLink::new(&endpoint);
        let frame = Frame::encode(&unpooled.buffers, &unpooled.id_gen, |out, _| {
            out.extend_from_slice(&[1; 256]);
            Ok(Uuid::from_u128(1))
        })?;
        unpooled.buffers.put(frame.payload);
        assert_eq!(unpooled.buffers.take().capacity(), 0);

        let pooled = ProbeLink::pooled(&endpoint);
        let mut frames = Vec::new();
        for i in 1..=(WINDOW + 2) {
            frames.push(Frame::encode(&pooled.buffers, &pooled.id_gen, |out, _| {
                out.resize(256, i as u8);
                Ok(Uuid::from_u128(i as u128))
            })?);
        }
        let expected_cap = frames[0].payload.capacity();
        for frame in frames {
            pooled.buffers.put(frame.payload);
        }
        assert_eq!(pooled.buffers.buffers.borrow().len(), WINDOW);
        let reused = Frame::encode(&pooled.buffers, &pooled.id_gen, |out, _| {
            assert!(out.is_empty());
            assert_eq!(out.capacity(), expected_cap);
            out.extend_from_slice(b"reused");
            Ok(Uuid::from_u128(99))
        })?;
        assert_eq!(reused.payload.capacity(), expected_cap);
        Ok(())
    }

    #[test]
    fn validates_stream_and_domain_before_subscribing() {
        let mut cfg = DaemonConfig::default();
        assert!(validate_route(&cfg).is_ok());
        for invalid in [
            "",
            " .",
            "a.b",
            "*",
            "stream>",
            "a/b",
            "a\\b",
            "edge\r",
            &"a".repeat(MAX_META_LEN + 1),
        ] {
            cfg.events_stream = invalid.into();
            assert!(validate_route(&cfg).is_err());
            cfg.events_stream = "events".into();
            cfg.nats_domain = Some(invalid.into());
            assert!(validate_route(&cfg).is_err());
            cfg.nats_domain = None;
        }
        cfg.nats_domain = Some("edge_1".into());
        assert!(validate_route(&cfg).is_ok());
    }
}

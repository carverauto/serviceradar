// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::{
    collections::VecDeque,
    net::SocketAddr,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use bytes::{Bytes, BytesMut};
use jetstream_push::{
    INLINE_PAYLOAD_LIMIT, IngressIdGenerator, PublishError, PublishTicket, Publisher,
};
use tokio::time::timeout;
use tonic::transport::{ClientTlsConfig, Endpoint};

use crate::{
    batch::{BatchBuilder, BatchPushError, Route},
    config::{
        Event, FailGuard, PendingBatch, SessionConfig, build_request, count_samples, init_buf_pool,
        recycle_buffer, sync_sleep, unix_nanos,
    },
    gnmi::{self, g_nmi_client::GNmiClient},
    grpc_frame::{GrpcFrameReader, open_subscribe},
    projection::{self, MAX_FRAME_BYTES, VisitOutcome},
};

const MAX_CONFIGURED_IN_FLIGHT: usize = 16;

/// A single device stream with zero-alloc multi-leaf batching and bounded PubAck
/// pipelining. Fatal errors or cancellation close the session and increment generation.
pub struct Subscription {
    frames: Option<GrpcFrameReader>,
    route: Route,
    builder: BatchBuilder,
    config: SessionConfig,
    id_gen: IngressIdGenerator,
    generation: u64,
    pending: VecDeque<PendingBatch>,
    inline_buf: BytesMut,
    buf_pool: Vec<BytesMut>,
    buf_cap: usize,
    deferred_frame: Option<Bytes>,
    deferred_sync: bool,
    pending_gap: Option<Event>,
}

impl Subscription {
    /// Start the default in-octets profile with verified TLS, ALPN h2 and initial values.
    pub async fn open(
        addr: SocketAddr,
        server_name: &str,
        roots: rustls::RootCertStore,
        interval: Duration,
        route: Route,
    ) -> Result<Self> {
        Self::open_with_config(
            addr,
            server_name,
            roots,
            interval,
            route,
            SessionConfig::default(),
        )
        .await
    }

    /// Start a device subscription using the provided profile and timeouts.
    pub async fn open_with_config(
        addr: SocketAddr,
        server_name: &str,
        roots: rustls::RootCertStore,
        interval: Duration,
        route: Route,
        config: SessionConfig,
    ) -> Result<Self> {
        let interval_ns = u64::try_from(interval.as_nanos())?;
        ensure!(interval_ns > 0, "zero sample interval");
        ensure!(!roots.is_empty(), "missing device trust roots");
        ensure!(
            (1..=MAX_CONFIGURED_IN_FLIGHT).contains(&config.profile.max_in_flight),
            "max_in_flight out of range"
        );
        ensure!(config.profile.batch.max_points > 0, "zero max_points");
        ensure!(config.profile.batch.max_bytes > 0, "zero max_bytes");

        let tls = ClientTlsConfig::new()
            .domain_name(server_name)
            .trust_anchors(roots.roots);
        let endpoint = Endpoint::from_shared(format!("https://{addr}"))?
            .tcp_nodelay(true)
            .http2_adaptive_window(false)
            .initial_connection_window_size(config.profile.connection_window_bytes)
            .initial_stream_window_size(config.profile.stream_window_bytes)
            .tls_config(tls)?
            .connect_timeout(config.connect_timeout);
        let leaves = config.profile.leaves;
        let frames = timeout(config.setup_timeout, async {
            let channel = endpoint.connect().await?;
            let caps = GNmiClient::new(channel.clone())
                .max_decoding_message_size(MAX_FRAME_BYTES)
                .capabilities(gnmi::CapabilityRequest::default())
                .await?
                .into_inner();
            ensure!(
                caps.supported_encodings
                    .contains(&(gnmi::Encoding::Proto as i32))
                    && caps
                        .supported_models
                        .iter()
                        .any(|model| model.name == "openconfig-interfaces"),
                "target lacks PROTO or openconfig-interfaces"
            );
            open_subscribe(channel, build_request(interval_ns, leaves), MAX_FRAME_BYTES).await
        })
        .await
        .context("gNMI session setup timed out")??;

        let buf_cap = config.profile.batch.max_bytes.max(Route::MAX_BATCH_BYTES);
        let inline_buf = BytesMut::with_capacity(buf_cap.min(INLINE_PAYLOAD_LIMIT));
        let buf_pool = init_buf_pool(buf_cap, config.profile.max_in_flight);
        Ok(Self {
            frames: Some(frames),
            builder: BatchBuilder::with_leaves(&route, config.profile.batch, leaves.active_mask()),
            route,
            config,
            id_gen: IngressIdGenerator::new(),
            generation: 1,
            pending: VecDeque::with_capacity(config.profile.max_in_flight),
            inline_buf,
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
        })
    }

    #[inline]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Close the stream, cancel any in-flight publish tickets, and advance generation.
    pub fn close(&mut self, publisher: &Publisher) {
        self.frames = None;
        self.deferred_frame = None;
        self.deferred_sync = false;
        self.pending_gap = None;
        self.builder.clear();
        while let Some(item) = self.pending.pop_front() {
            publisher.cancel(item.ticket);
            recycle_buffer(&mut self.buf_pool, item.body, self.buf_cap);
        }
        self.generation = self.generation.wrapping_add(1);
    }

    /// Advance the session until the next durable `Stored`, `Synchronized`, or `Gap` event.
    /// Flush deadline expiry never closes the HTTP/2 stream. External cancellation or any
    /// fatal error closes the stream, cancels remaining tickets, and increments generation.
    pub async fn step(&mut self, publisher: &Publisher, stream: &str) -> Result<Event> {
        let mut frames = self.frames.take().context("gNMI session closed")?;
        let max_in_flight = self
            .config
            .profile
            .max_in_flight
            .min(publisher.capacity().max(1));
        let mut guard = FailGuard {
            pending: &mut self.pending,
            inline_buf: &mut self.inline_buf,
            buf_pool: &mut self.buf_pool,
            buf_cap: self.buf_cap,
            publisher,
            generation: &mut self.generation,
            armed: true,
        };

        let flush_sleep = tokio::time::sleep(Duration::ZERO);
        tokio::pin!(flush_sleep);
        let mut flush_armed_at: Option<Instant> = None;
        let ack_sleep = tokio::time::sleep(Duration::ZERO);
        tokio::pin!(ack_sleep);
        let mut ack_armed_at: Option<Instant> = None;

        let event = 'step: loop {
            if !guard.pending.is_empty()
                && (self.deferred_sync
                    || self.pending_gap.is_some()
                    || guard.pending.len() >= max_in_flight)
            {
                break 'step guard.wait_oldest().await?;
            }
            if self.deferred_sync {
                self.deferred_sync = false;
                break 'step Event::Synchronized;
            }
            if let Some(gap) = self.pending_gap.take() {
                break 'step gap;
            }

            let frame = if let Some(df) = self.deferred_frame.take() {
                df
            } else {
                let flush_dl = self
                    .builder
                    .first_instant()
                    .map(|inst| inst + self.builder.max_age());
                sync_sleep(flush_sleep.as_mut(), &mut flush_armed_at, flush_dl);
                let ack_info = guard
                    .pending
                    .front()
                    .map(|p| (p.ticket, p.enqueued_at + publisher.ack_timeout()));
                let ack_ticket = ack_info.map(|(ticket, _)| ticket);
                sync_sleep(
                    ack_sleep.as_mut(),
                    &mut ack_armed_at,
                    ack_info.map(|(_, dl)| dl),
                );
                let next_event = tokio::select! {
                    biased;
                    ack = std::future::poll_fn(|cx| publisher.poll_ack(ack_ticket.expect("checked"), cx)),
                        if ack_ticket.is_some() => {
                        let ack = ack.map_err(anyhow::Error::msg)?;
                        let item = guard.pending.pop_front().expect("checked non-empty");
                        recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
                        break 'step Event::Stored {
                            sequence: ack.sequence,
                            points: item.points,
                        };
                    }
                    _ = &mut ack_sleep, if ack_ticket.is_some() => {
                        return Err(anyhow::anyhow!("publish timed out"));
                    }
                    res = frames.message() => Some(res?.context("gNMI stream ended")?),
                    _ = &mut flush_sleep, if flush_armed_at.is_some() => None,
                };
                match next_event {
                    Some(frame) => frame,
                    None => {
                        // Internal flush timer: keep `frames` open, flush & confirm promptly.
                        enqueue_batch(
                            &mut self.builder,
                            &self.route,
                            &mut self.id_gen,
                            &mut guard,
                            stream,
                        )
                        .await?;
                        break 'step guard.wait_oldest().await?;
                    }
                }
            };

            let started_empty = self.builder.is_empty();
            let (batch_received_ns, batch_received_inst) = if started_empty {
                (unix_nanos()?, Instant::now())
            } else {
                (0, self.builder.first_instant().expect("non-empty batch"))
            };
            let cp = self.builder.begin_group();
            let leaves = self.config.profile.leaves;
            let mut push_err: Option<BatchPushError> = None;
            let outcome = projection::visit(&frame, &mut |sample| {
                if !leaves.allows(sample.leaf) {
                    return Err("unrequested leaf");
                }
                if let Err(err) =
                    self.builder
                        .push_validated_at(sample, batch_received_ns, batch_received_inst)
                {
                    push_err = Some(err);
                    return Err("batch push deferred");
                }
                Ok(())
            });

            if let Some(err) = push_err {
                self.builder.rollback_group(cp);
                match err {
                    BatchPushError::Full if !started_empty => {
                        self.deferred_frame = Some(frame);
                        enqueue_batch(
                            &mut self.builder,
                            &self.route,
                            &mut self.id_gen,
                            &mut guard,
                            stream,
                        )
                        .await?;
                        continue 'step;
                    }
                    BatchPushError::Full | BatchPushError::Oversized => {
                        let gap = Event::Gap {
                            dropped_points: count_samples(&frame),
                            reason: if matches!(err, BatchPushError::Full) {
                                "atomic notification exceeds batch limit"
                            } else {
                                "sample exceeds batch limit"
                            },
                        };
                        if !guard.pending.is_empty() {
                            self.pending_gap = Some(gap);
                            break 'step guard.wait_oldest().await?;
                        }
                        break 'step gap;
                    }
                    BatchPushError::Invalid(reason) => return Err(anyhow::Error::msg(reason)),
                }
            }

            match outcome.map_err(anyhow::Error::msg)? {
                VisitOutcome::Sync => {
                    if !self.builder.is_empty() {
                        enqueue_batch(
                            &mut self.builder,
                            &self.route,
                            &mut self.id_gen,
                            &mut guard,
                            stream,
                        )
                        .await?;
                    }
                    self.deferred_sync = true;
                }
                VisitOutcome::Samples { .. } => {
                    if self.builder.len() >= self.builder.max_points() {
                        enqueue_batch(
                            &mut self.builder,
                            &self.route,
                            &mut self.id_gen,
                            &mut guard,
                            stream,
                        )
                        .await?;
                    }
                }
            }
        };

        guard.armed = false;
        self.frames = Some(frames);
        Ok(event)
    }
}

async fn enqueue_owned(
    guard: &mut FailGuard<'_>,
    subject: &[u8],
    stream: &[u8],
    msg_id: &[u8],
    body: Bytes,
    hdr_bound: usize,
) -> Result<(PublishTicket, Option<Bytes>)> {
    loop {
        match guard
            .publisher
            .enqueue(subject, stream, None, msg_id, body.clone())
        {
            Ok(ticket) => return Ok((ticket, Some(body))),
            Err(PublishError::QueueFull) => {
                guard
                    .publisher
                    .wait_capacity(hdr_bound)
                    .await
                    .map_err(anyhow::Error::msg)?;
            }
            Err(err) => return Err(anyhow::Error::msg(err)),
        }
    }
}

async fn enqueue_batch(
    builder: &mut BatchBuilder,
    route: &Route,
    id_gen: &mut IngressIdGenerator,
    guard: &mut FailGuard<'_>,
    stream: &str,
) -> Result<()> {
    let mut id_buf = [0u8; 32];
    let msg_id = id_gen.next_into(&mut id_buf);
    let emitted_ns = unix_nanos()?;
    let subject = route.subject_bytes();
    let stream_bytes = stream.as_bytes();
    let msg_id_bytes = msg_id.as_bytes();
    let mut pooled = (guard.buf_cap > INLINE_PAYLOAD_LIMIT).then(|| {
        guard
            .buf_pool
            .pop()
            .unwrap_or_else(|| BytesMut::with_capacity(guard.buf_cap))
    });
    let points = {
        let out = pooled.as_mut().unwrap_or(&mut *guard.inline_buf);
        builder
            .finish_validated(route, msg_id, emitted_ns, out)
            .map_err(anyhow::Error::msg)?
    };
    let len = pooled
        .as_ref()
        .map_or(guard.inline_buf.len(), BytesMut::len);
    let hdr_bound = guard.publisher.header_overhead_bound(
        subject.len(),
        stream_bytes.len(),
        msg_id_bytes.len(),
    );
    let inline_ticket = if len <= INLINE_PAYLOAD_LIMIT {
        let needed = len.saturating_add(hdr_bound);
        loop {
            let slice: &[u8] = pooled.as_deref().unwrap_or(guard.inline_buf);
            match guard
                .publisher
                .enqueue_slice(subject, stream_bytes, None, msg_id_bytes, slice)
            {
                Ok(ticket) => {
                    if let Some(mut buf) = pooled.take() {
                        buf.clear();
                        if guard.buf_pool.len() < guard.buf_pool.capacity() {
                            guard.buf_pool.push(buf);
                        }
                    } else {
                        guard.inline_buf.clear();
                    }
                    break Some(ticket);
                }
                Err(PublishError::QueueFull) => match guard.publisher.wait_capacity(needed).await {
                    Ok(()) => {}
                    Err(PublishError::PayloadTooLarge) => break None,
                    Err(err) => return Err(anyhow::Error::msg(err)),
                },
                Err(PublishError::PayloadTooLarge) => break None,
                Err(err) => return Err(anyhow::Error::msg(err)),
            }
        }
    } else {
        None
    };
    let (ticket, body) = match inline_ticket {
        Some(ticket) => (ticket, None),
        None => {
            let body = if let Some(buf) = pooled.take() {
                buf.freeze()
            } else {
                let body = Bytes::copy_from_slice(guard.inline_buf);
                guard.inline_buf.clear();
                body
            };
            enqueue_owned(guard, subject, stream_bytes, msg_id_bytes, body, hdr_bound).await?
        }
    };
    guard.pending.push_back(PendingBatch {
        ticket,
        points,
        body,
        enqueued_at: Instant::now(),
    });
    Ok(())
}

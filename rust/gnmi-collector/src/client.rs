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
use tonic::transport::{Channel, ClientTlsConfig, Endpoint, Identity};

use crate::{
    batch::{BatchBuilder, BatchPushError, Route},
    config::{
        CapabilitiesModel, CapabilitiesReport, CompiledProfile, Event, FailGuard, LeafSelection,
        PendingBatch, SessionConfig, build_request, count_samples, count_updates_in_frame,
        init_buf_pool, recycle_buffer, sync_sleep, unix_nanos,
    },
    gnmi::{self, g_nmi_client::GNmiClient},
    grpc_frame::{GrpcAuthMetadata, GrpcFrameReader, open_subscribe_with_auth},
    projection::{self, CompiledVisitOutcome, MAX_FRAME_BYTES, VisitOutcome},
};

const MAX_CONFIGURED_IN_FLIGHT: usize = 16;

#[derive(Clone, Copy, Debug, Default)]
pub struct SessionStats {
    pub dropped_points: u64,
    pub gap_events: u64,
    pub last_puback_latency_ns: u64,
    pub in_flight_batches: usize,
    pub synchronized: bool,
}

/// Standalone unary gNMI `Capabilities` probe over verified TLS.
pub async fn probe_capabilities(
    addr: SocketAddr,
    server_name: &str,
    roots: rustls::RootCertStore,
    client_identity: Option<(Vec<u8>, Vec<u8>)>,
    auth: Option<&GrpcAuthMetadata>,
    timeout_dur: Duration,
) -> Result<CapabilitiesReport> {
    ensure!(!roots.is_empty(), "missing device trust roots");
    let mut tls = ClientTlsConfig::new()
        .domain_name(server_name)
        .trust_anchors(roots.roots);
    if let Some((cert, key)) = client_identity {
        tls = tls.identity(Identity::from_pem(cert, key));
    }
    let endpoint = Endpoint::from_shared(format!("https://{addr}"))?
        .tcp_nodelay(true)
        .tls_config(tls)?
        .connect_timeout(timeout_dur);

    let endpoint_label = format!("{addr}");
    let started = Instant::now();
    let res = timeout(timeout_dur, async {
        let channel = endpoint.connect().await?;
        let mut req = tonic::Request::new(gnmi::CapabilityRequest::default());
        if let Some(auth) = auth {
            auth.apply_to_tonic_metadata(req.metadata_mut())?;
        }
        let resp = GNmiClient::new(channel)
            .max_decoding_message_size(MAX_FRAME_BYTES)
            .capabilities(req)
            .await?
            .into_inner();
        Ok::<_, anyhow::Error>(resp)
    })
    .await;
    let latency_ms = started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64;

    match res {
        Ok(Ok(caps)) => Ok(build_capabilities_report(endpoint_label, caps, latency_ms)),
        Ok(Err(err)) => Ok(CapabilitiesReport {
            endpoint: endpoint_label,
            supported: false,
            has_proto: false,
            openconfig_interfaces_supported: false,
            openconfig_qos: false,
            openconfig_platform_transceiver: false,
            wjh_supported: false,
            supported_encodings: Vec::new(),
            supported_models: Vec::new(),
            gnmi_version: String::new(),
            latency_ms,
            error_code: Some("probe_failed".to_owned()),
            error_detail: Some(err.to_string()),
        }),
        Err(_) => Ok(CapabilitiesReport {
            endpoint: endpoint_label,
            supported: false,
            has_proto: false,
            openconfig_interfaces_supported: false,
            openconfig_qos: false,
            openconfig_platform_transceiver: false,
            wjh_supported: false,
            supported_encodings: Vec::new(),
            supported_models: Vec::new(),
            gnmi_version: String::new(),
            latency_ms,
            error_code: Some("timeout".to_owned()),
            error_detail: Some("gNMI Capabilities timed out".to_owned()),
        }),
    }
}

pub fn build_capabilities_report(
    endpoint: String,
    caps: gnmi::CapabilityResponse,
    latency_ms: u64,
) -> CapabilitiesReport {
    let has_proto = caps
        .supported_encodings
        .contains(&(gnmi::Encoding::Proto as i32));
    let supported_encodings = caps
        .supported_encodings
        .iter()
        .map(|&code| match gnmi::Encoding::try_from(code) {
            Ok(gnmi::Encoding::Json) => "JSON".to_owned(),
            Ok(gnmi::Encoding::Bytes) => "BYTES".to_owned(),
            Ok(gnmi::Encoding::Proto) => "PROTO".to_owned(),
            Ok(gnmi::Encoding::Ascii) => "ASCII".to_owned(),
            Ok(gnmi::Encoding::JsonIetf) => "JSON_IETF".to_owned(),
            Err(_) => format!("UNKNOWN({code})"),
        })
        .collect();
    let mut openconfig_interfaces_supported = false;
    let mut openconfig_qos = false;
    let mut openconfig_platform_transceiver = false;
    let mut wjh_supported = false;
    let supported_models = caps
        .supported_models
        .into_iter()
        .map(|m| {
            let lower = m.name.to_ascii_lowercase();
            if lower == "openconfig-interfaces" {
                openconfig_interfaces_supported = true;
            }
            if lower == "openconfig-qos" || lower.contains("openconfig-qos") {
                openconfig_qos = true;
            }
            if lower == "openconfig-platform-transceiver" || lower.contains("platform-transceiver")
            {
                openconfig_platform_transceiver = true;
            }
            if lower.contains("what-just-happened") || lower.contains("wjh") {
                wjh_supported = true;
            }
            CapabilitiesModel {
                name: m.name,
                organization: m.organization,
                version: m.version,
            }
        })
        .collect();
    let supported = has_proto && openconfig_interfaces_supported;
    CapabilitiesReport {
        endpoint,
        supported,
        has_proto,
        openconfig_interfaces_supported,
        openconfig_qos,
        openconfig_platform_transceiver,
        wjh_supported,
        supported_encodings,
        supported_models,
        gnmi_version: caps.g_nmi_version,
        latency_ms,
        error_code: (!supported).then(|| "incompatible_capabilities".to_owned()),
        error_detail: (!supported)
            .then(|| "target lacks Encoding::Proto or openconfig-interfaces".to_owned()),
    }
}

/// A single device stream with zero-alloc multi-leaf batching and bounded PubAck
/// pipelining. Fatal errors or cancellation close the session and increment generation.
pub struct Subscription {
    frames: Option<GrpcFrameReader>,
    route: Route,
    builder: BatchBuilder,
    legacy_leaves: LeafSelection,
    compiled_profile: Option<CompiledProfile>,
    max_in_flight: usize,
    id_gen: IngressIdGenerator,
    generation: u64,
    pending: VecDeque<PendingBatch>,
    queued_events: VecDeque<Event>,
    inline_buf: BytesMut,
    buf_pool: Vec<BytesMut>,
    buf_cap: usize,
    deferred_frame: Option<Bytes>,
    deferred_sync: bool,
    pending_gap: Option<Event>,
    stats: SessionStats,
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

    /// Start a device subscription using the provided legacy profile and timeouts.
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
            open_subscribe_with_auth(
                channel,
                build_request(interval_ns, leaves),
                MAX_FRAME_BYTES,
                None,
            )
            .await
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
            legacy_leaves: leaves,
            compiled_profile: None,
            max_in_flight: config.profile.max_in_flight,
            id_gen: IngressIdGenerator::new(),
            generation: 1,
            pending: VecDeque::with_capacity(config.profile.max_in_flight),
            queued_events: VecDeque::new(),
            inline_buf,
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
            stats: SessionStats::default(),
        })
    }

    /// Start a compiled-profile subscription over verified TLS (with optional mTLS + auth).
    #[allow(clippy::too_many_arguments)]
    pub async fn open_with_profile(
        addr: SocketAddr,
        server_name: &str,
        roots: rustls::RootCertStore,
        client_identity: Option<(Vec<u8>, Vec<u8>)>,
        auth: Option<&GrpcAuthMetadata>,
        route: Route,
        profile: CompiledProfile,
        connect_timeout: Duration,
        setup_timeout: Duration,
    ) -> Result<Self> {
        ensure!(!roots.is_empty(), "missing device trust roots");
        let mut tls = ClientTlsConfig::new()
            .domain_name(server_name)
            .trust_anchors(roots.roots);
        if let Some((cert, key)) = client_identity {
            tls = tls.identity(Identity::from_pem(cert, key));
        }
        let endpoint = Endpoint::from_shared(format!("https://{addr}"))?
            .tcp_nodelay(true)
            .http2_adaptive_window(false)
            .initial_connection_window_size(profile.connection_window_bytes)
            .initial_stream_window_size(profile.stream_window_bytes)
            .tls_config(tls)?
            .connect_timeout(connect_timeout);

        let channel = timeout(connect_timeout, endpoint.connect())
            .await
            .context("gNMI connect timed out")??;
        Self::open_on_channel(channel, auth, route, profile, setup_timeout).await
    }

    /// Open Capabilities + Subscribe over an already-established tonic Channel (e.g., grpctunnel).
    pub async fn open_on_channel(
        channel: Channel,
        auth: Option<&GrpcAuthMetadata>,
        route: Route,
        profile: CompiledProfile,
        setup_timeout: Duration,
    ) -> Result<Self> {
        ensure!(
            (1..=MAX_CONFIGURED_IN_FLIGHT).contains(&profile.max_in_flight),
            "max_in_flight out of range"
        );
        let sub_req = profile.build_subscribe_request();
        let frames = timeout(setup_timeout, async {
            let mut req = tonic::Request::new(gnmi::CapabilityRequest::default());
            if let Some(auth) = auth {
                auth.apply_to_tonic_metadata(req.metadata_mut())?;
            }
            let caps = GNmiClient::new(channel.clone())
                .max_decoding_message_size(MAX_FRAME_BYTES)
                .capabilities(req)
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
            open_subscribe_with_auth(channel, sub_req, MAX_FRAME_BYTES, auth).await
        })
        .await
        .context("gNMI session setup timed out")??;

        let buf_cap = profile.batch.max_bytes.max(Route::MAX_BATCH_BYTES);
        let inline_buf = BytesMut::with_capacity(buf_cap.min(INLINE_PAYLOAD_LIMIT));
        let buf_pool = init_buf_pool(buf_cap, profile.max_in_flight);
        let max_in_flight = profile.max_in_flight;
        let builder =
            BatchBuilder::for_compiled_profile(&route, profile.batch, profile.active_mask);
        Ok(Self {
            frames: Some(frames),
            route,
            builder,
            legacy_leaves: LeafSelection::StandardInterface,
            compiled_profile: Some(profile),
            max_in_flight,
            id_gen: IngressIdGenerator::new(),
            generation: 1,
            pending: VecDeque::with_capacity(max_in_flight),
            queued_events: VecDeque::new(),
            inline_buf,
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
            stats: SessionStats::default(),
        })
    }

    #[inline]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    #[inline]
    pub fn stats(&self) -> SessionStats {
        SessionStats {
            in_flight_batches: self.pending.len(),
            ..self.stats
        }
    }

    /// Close the stream, cancel any in-flight publish tickets, and advance generation.
    pub fn close(&mut self, publisher: &Publisher) {
        self.frames = None;
        self.deferred_frame = None;
        self.deferred_sync = false;
        self.pending_gap = None;
        self.queued_events.clear();
        self.builder.clear();
        while let Some(item) = self.pending.pop_front() {
            publisher.cancel(item.ticket);
            recycle_buffer(&mut self.buf_pool, item.body, self.buf_cap);
        }
        self.stats.synchronized = false;
        self.generation = self.generation.wrapping_add(1);
    }

    /// Advance the session until the next durable `Stored`, `Synchronized`, `Gap`, or `NotificationEvent`.
    /// Flush deadline expiry never closes the HTTP/2 stream. External cancellation or any
    /// fatal error closes the stream, cancels remaining tickets, and increments generation.
    pub async fn step(&mut self, publisher: &Publisher, stream: &str) -> Result<Event> {
        if let Some(ev) = self.queued_events.pop_front() {
            return Ok(ev);
        }
        let mut frames = self.frames.take().context("gNMI session closed")?;
        let max_in_flight = self.max_in_flight.min(publisher.capacity().max(1));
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
                    || !self.queued_events.is_empty()
                    || guard.pending.len() >= max_in_flight)
            {
                let lat_start = guard.pending.front().map(|p| p.enqueued_at);
                let ev = guard.wait_oldest().await?;
                if let Some(st) = lat_start {
                    self.stats.last_puback_latency_ns =
                        st.elapsed().as_nanos().min(u128::from(u64::MAX)) as u64;
                }
                break 'step ev;
            }
            if let Some(ev) = self.queued_events.pop_front() {
                break 'step ev;
            }
            if self.deferred_sync {
                self.deferred_sync = false;
                self.stats.synchronized = true;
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
                        self.stats.last_puback_latency_ns =
                            item.enqueued_at.elapsed().as_nanos().min(u128::from(u64::MAX)) as u64;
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
                        let lat_start = guard.pending.front().map(|p| p.enqueued_at);
                        let ev = guard.wait_oldest().await?;
                        if let Some(st) = lat_start {
                            self.stats.last_puback_latency_ns =
                                st.elapsed().as_nanos().min(u128::from(u64::MAX)) as u64;
                        }
                        break 'step ev;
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
            let mut push_err: Option<BatchPushError> = None;

            let outcome_sync = if let Some(compiled) = &self.compiled_profile {
                let outcome = projection::visit_compiled(
                    &frame,
                    compiled,
                    &mut |sample| {
                        if let Err(err) = self.builder.push_mapped_validated_at(
                            &sample,
                            batch_received_ns,
                            batch_received_inst,
                        ) {
                            push_err = Some(err);
                            return Err("batch push deferred");
                        }
                        Ok(())
                    },
                    &mut |ev| {
                        let val_str = match ev.value {
                            projection::EventValue::Text(s) => s.to_owned(),
                            projection::EventValue::Uint64(u) => u.to_string(),
                            projection::EventValue::Bool(b) => b.to_string(),
                        };
                        let attrs = ev
                            .attrs()
                            .iter()
                            .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                            .collect();
                        self.queued_events.push_back(Event::NotificationEvent {
                            kind: ev.kind,
                            timestamp_ns: ev.timestamp_ns,
                            value: val_str,
                            attrs,
                        });
                        Ok(())
                    },
                );
                if push_err.is_some() {
                    self.queued_events.clear();
                }
                match outcome {
                    Ok(CompiledVisitOutcome::Sync) => Ok(true),
                    Ok(CompiledVisitOutcome::Notification { .. }) => Ok(false),
                    Err(e) => Err(e),
                }
            } else {
                let leaves = self.legacy_leaves;
                let outcome = projection::visit(&frame, &mut |sample| {
                    if !leaves.allows(sample.leaf) {
                        return Err("unrequested leaf");
                    }
                    if let Err(err) = self.builder.push_validated_at(
                        sample,
                        batch_received_ns,
                        batch_received_inst,
                    ) {
                        push_err = Some(err);
                        return Err("batch push deferred");
                    }
                    Ok(())
                });
                match outcome {
                    Ok(VisitOutcome::Sync) => Ok(true),
                    Ok(VisitOutcome::Samples { .. }) => Ok(false),
                    Err(e) => Err(e),
                }
            };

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
                        let dropped = if self.compiled_profile.is_some() {
                            count_updates_in_frame(&frame)
                        } else {
                            count_samples(&frame)
                        };
                        self.stats.dropped_points =
                            self.stats.dropped_points.saturating_add(dropped as u64);
                        self.stats.gap_events = self.stats.gap_events.saturating_add(1);
                        let gap = Event::Gap {
                            dropped_points: dropped,
                            reason: if matches!(err, BatchPushError::Full) {
                                "atomic notification exceeds batch limit"
                            } else {
                                "sample exceeds batch limit"
                            },
                        };
                        if !guard.pending.is_empty() {
                            self.pending_gap = Some(gap);
                            let ev = guard.wait_oldest().await?;
                            break 'step ev;
                        }
                        break 'step gap;
                    }
                    BatchPushError::Invalid(reason) => return Err(anyhow::Error::msg(reason)),
                }
            }

            let is_sync = outcome_sync.map_err(anyhow::Error::msg)?;
            if is_sync {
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
            } else if self.builder.len() >= self.builder.max_points() {
                enqueue_batch(
                    &mut self.builder,
                    &self.route,
                    &mut self.id_gen,
                    &mut guard,
                    stream,
                )
                .await?;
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

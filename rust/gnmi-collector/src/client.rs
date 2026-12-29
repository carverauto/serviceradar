// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::{
    collections::VecDeque,
    net::SocketAddr,
    sync::Arc,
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
        init_buf_pool, model_matches_interfaces, model_matches_qos, model_matches_transceiver,
        model_matches_wjh, recycle_buffer, sync_sleep, unix_nanos,
    },
    gnmi::{self, g_nmi_client::GNmiClient},
    grpc_frame::{GrpcAuthMetadata, GrpcFrameReader, open_subscribe_with_auth},
    leases::LeaseOwnershipMask,
    projection::{self, CompiledVisitOutcome, MAX_FRAME_BYTES, VisitOutcome},
};

const MAX_CONFIGURED_IN_FLIGHT: usize = 16;
const MAX_PUBLISH_ATTEMPTS: u8 = 3;
const DEFAULT_DUPLICATE_WINDOW: Duration = Duration::from_secs(120);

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
            if model_matches_interfaces(&m.name) {
                openconfig_interfaces_supported = true;
            }
            if model_matches_qos(&m.name) {
                openconfig_qos = true;
            }
            if model_matches_transceiver(&m.name) {
                openconfig_platform_transceiver = true;
            }
            if model_matches_wjh(&m.name) {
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
    buf_pool: Vec<BytesMut>,
    buf_cap: usize,
    deferred_frame: Option<(Bytes, usize)>,
    deferred_sync: bool,
    pending_gap: Option<Event>,
    lease_guard: Option<(Arc<LeaseOwnershipMask>, u16)>,
    duplicate_window: Duration,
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
                        .any(|model| model_matches_interfaces(&model.name)),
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
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
            lease_guard: None,
            duplicate_window: DEFAULT_DUPLICATE_WINDOW,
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
            profile.validate_capabilities(&caps)?;
            open_subscribe_with_auth(channel, sub_req, MAX_FRAME_BYTES, auth).await
        })
        .await
        .context("gNMI session setup timed out")??;

        let buf_cap = profile.batch.max_bytes.max(Route::MAX_BATCH_BYTES);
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
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
            lease_guard: None,
            duplicate_window: DEFAULT_DUPLICATE_WINDOW,
            stats: SessionStats::default(),
        })
    }

    pub fn set_lease_guard(&mut self, lease_mask: Arc<LeaseOwnershipMask>, block_id: u16) {
        self.lease_guard = Some((lease_mask, block_id));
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

    /// Close the stream, cancel any in-flight publish tickets, account for unconfirmed work,
    /// and advance generation.
    pub fn close(&mut self, publisher: &Publisher) {
        self.frames = None;
        self.deferred_frame = None;
        self.deferred_sync = false;
        self.pending_gap = None;
        self.queued_events.clear();
        let mut unconfirmed = self.builder.len();
        self.builder.clear();
        while let Some(item) = self.pending.pop_front() {
            unconfirmed = unconfirmed.saturating_add(item.points);
            publisher.cancel(item.ticket);
            recycle_buffer(&mut self.buf_pool, item.body, self.buf_cap);
        }
        if unconfirmed > 0 {
            self.stats.dropped_points =
                self.stats.dropped_points.saturating_add(unconfirmed as u64);
            self.stats.gap_events = self.stats.gap_events.saturating_add(1);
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
        let lease_guard = self.lease_guard.clone();
        let duplicate_window = self.duplicate_window;
        let mut guard = FailGuard {
            pending: &mut self.pending,
            builder: &mut self.builder,
            stats: &mut self.stats,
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
        let lease_sleep = tokio::time::sleep(Duration::ZERO);
        tokio::pin!(lease_sleep);
        let mut lease_armed_at: Option<Instant> = None;

        let event = 'step: loop {
            check_lease_authority(&lease_guard)?;
            if !guard.pending.is_empty()
                && (self.deferred_sync
                    || self.pending_gap.is_some()
                    || !self.queued_events.is_empty()
                    || guard.pending.len() >= max_in_flight)
            {
                let ev = wait_or_retry_oldest(
                    &mut guard,
                    &self.route,
                    stream,
                    &lease_guard,
                    duplicate_window,
                )
                .await?;
                break 'step ev;
            }
            if let Some(ev) = self.queued_events.pop_front() {
                break 'step ev;
            }
            if self.deferred_sync {
                self.deferred_sync = false;
                guard.stats.synchronized = true;
                break 'step Event::Synchronized;
            }
            if let Some(gap) = self.pending_gap.take() {
                break 'step gap;
            }

            let (frame, start_idx) = if let Some(df) = self.deferred_frame.take() {
                df
            } else {
                let flush_dl = guard
                    .builder
                    .first_instant()
                    .map(|inst| inst + guard.builder.max_age());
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
                let lease_dl = lease_guard_deadline(&lease_guard)?;
                sync_sleep(lease_sleep.as_mut(), &mut lease_armed_at, lease_dl);

                let next_event = tokio::select! {
                    biased;
                    _ = &mut lease_sleep, if lease_armed_at.is_some() => {
                        if lease_guard_deadline(&lease_guard)?.is_none() {
                            return Err(anyhow::anyhow!("block lease expired"));
                        }
                        continue 'step;
                    }
                    ack = std::future::poll_fn(|cx| publisher.poll_ack(ack_ticket.expect("checked"), cx)),
                        if ack_ticket.is_some() => {
                        match ack {
                            Ok(ack) => {
                                let item = guard.pending.pop_front().expect("checked non-empty");
                                guard.stats.last_puback_latency_ns =
                                    item.enqueued_at.elapsed().as_nanos().min(u128::from(u64::MAX)) as u64;
                                recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
                                break 'step Event::Stored {
                                    sequence: ack.sequence,
                                    points: item.points,
                                };
                            }
                            Err(err) => {
                                retry_front_or_fail(
                                    &mut guard,
                                    &self.route,
                                    stream,
                                    &lease_guard,
                                    duplicate_window,
                                    err,
                                )
                                .await?;
                                continue 'step;
                            }
                        }
                    }
                    _ = &mut ack_sleep, if ack_ticket.is_some() => {
                        retry_front_or_fail(
                            &mut guard,
                            &self.route,
                            stream,
                            &lease_guard,
                            duplicate_window,
                            PublishError::Timeout,
                        )
                        .await?;
                        continue 'step;
                    }
                    res = frames.message() => {
                        if let Some(ticket) = ack_ticket {
                            publisher.release_owner(ticket);
                        }
                        Some(res?.context("gNMI stream ended")?)
                    }
                    _ = &mut flush_sleep, if flush_armed_at.is_some() => {
                        if let Some(ticket) = ack_ticket {
                            publisher.release_owner(ticket);
                        }
                        None
                    }
                };
                match next_event {
                    Some(frame) => (frame, 0usize),
                    None => {
                        check_lease_authority(&lease_guard)?;
                        enqueue_batch(
                            &self.route,
                            &mut self.id_gen,
                            &mut guard,
                            stream,
                            &lease_guard,
                        )
                        .await?;
                        let ev = wait_or_retry_oldest(
                            &mut guard,
                            &self.route,
                            stream,
                            &lease_guard,
                            duplicate_window,
                        )
                        .await?;
                        break 'step ev;
                    }
                }
            };

            let is_atomic =
                projection::notification_is_atomic(&frame).map_err(anyhow::Error::msg)?;
            let started_empty = guard.builder.is_empty();
            let (batch_received_ns, batch_received_inst) = if started_empty {
                (unix_nanos()?, Instant::now())
            } else {
                (0, guard.builder.first_instant().expect("non-empty batch"))
            };
            let cp = guard.builder.begin_group();
            let ev_cp = self.queued_events.len();
            let mut push_err: Option<(usize, BatchPushError)> = None;

            let outcome_sync = if let Some(compiled) = &self.compiled_profile {
                let outcome = projection::visit_compiled_from(
                    &frame,
                    compiled,
                    start_idx,
                    &mut |idx, sample| {
                        if let Err(err) = guard.builder.push_mapped_validated_at(
                            &sample,
                            batch_received_ns,
                            batch_received_inst,
                        ) {
                            push_err = Some((idx, err));
                            return Err("batch push deferred");
                        }
                        Ok(())
                    },
                    &mut |_idx, ev| {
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
                match outcome {
                    Ok(CompiledVisitOutcome::Sync) => Ok(true),
                    Ok(CompiledVisitOutcome::Notification { .. }) => Ok(false),
                    Err(e) => Err(e),
                }
            } else {
                let leaves = self.legacy_leaves;
                let outcome = projection::visit_from(&frame, start_idx, &mut |idx, sample| {
                    if !leaves.allows(sample.leaf) {
                        return Err("unrequested leaf");
                    }
                    if let Err(err) = guard.builder.push_validated_at(
                        sample,
                        batch_received_ns,
                        batch_received_inst,
                    ) {
                        push_err = Some((idx, err));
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

            if let Some((err_idx, err)) = push_err {
                if is_atomic {
                    guard.builder.rollback_group(cp);
                    self.queued_events.truncate(ev_cp);
                    match err {
                        BatchPushError::Full if !started_empty => {
                            self.deferred_frame = Some((frame, 0));
                            enqueue_batch(
                                &self.route,
                                &mut self.id_gen,
                                &mut guard,
                                stream,
                                &lease_guard,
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
                            guard.stats.dropped_points =
                                guard.stats.dropped_points.saturating_add(dropped as u64);
                            guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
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
                                let ev = wait_or_retry_oldest(
                                    &mut guard,
                                    &self.route,
                                    stream,
                                    &lease_guard,
                                    duplicate_window,
                                )
                                .await?;
                                break 'step ev;
                            }
                            break 'step gap;
                        }
                        BatchPushError::Invalid(reason) => return Err(anyhow::Error::msg(reason)),
                    }
                } else {
                    match err {
                        BatchPushError::Full => {
                            self.deferred_frame = Some((frame, err_idx));
                            enqueue_batch(
                                &self.route,
                                &mut self.id_gen,
                                &mut guard,
                                stream,
                                &lease_guard,
                            )
                            .await?;
                            continue 'step;
                        }
                        BatchPushError::Oversized => {
                            let total = count_updates_in_frame(&frame);
                            if err_idx + 1 < total {
                                self.deferred_frame = Some((frame, err_idx + 1));
                            }
                            guard.stats.dropped_points =
                                guard.stats.dropped_points.saturating_add(1);
                            guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
                            let gap = Event::Gap {
                                dropped_points: 1,
                                reason: "sample exceeds batch limit",
                            };
                            if !guard.pending.is_empty() {
                                self.pending_gap = Some(gap);
                                let ev = wait_or_retry_oldest(
                                    &mut guard,
                                    &self.route,
                                    stream,
                                    &lease_guard,
                                    duplicate_window,
                                )
                                .await?;
                                break 'step ev;
                            }
                            if !self.queued_events.is_empty() {
                                self.pending_gap = Some(gap);
                                break 'step self.queued_events.pop_front().expect("checked");
                            }
                            break 'step gap;
                        }
                        BatchPushError::Invalid(reason) => return Err(anyhow::Error::msg(reason)),
                    }
                }
            }

            let is_sync = outcome_sync.map_err(anyhow::Error::msg)?;
            if is_sync {
                if !guard.builder.is_empty() {
                    enqueue_batch(
                        &self.route,
                        &mut self.id_gen,
                        &mut guard,
                        stream,
                        &lease_guard,
                    )
                    .await?;
                }
                self.deferred_sync = true;
            } else if guard.builder.len() >= guard.builder.max_points() {
                enqueue_batch(
                    &self.route,
                    &mut self.id_gen,
                    &mut guard,
                    stream,
                    &lease_guard,
                )
                .await?;
            }
        };

        guard.armed = false;
        self.frames = Some(frames);
        Ok(event)
    }
}

#[inline]
fn check_lease_authority(lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>) -> Result<()> {
    if let Some((mask, block_id)) = lease_guard
        && !mask.holds(*block_id)
    {
        return Err(anyhow::anyhow!("block lease expired or revoked"));
    }
    Ok(())
}

#[inline]
fn lease_guard_deadline(
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
) -> Result<Option<Instant>> {
    let Some((mask, block_id)) = lease_guard else {
        return Ok(None);
    };
    let Some(dl) = mask.deadline(*block_id) else {
        return Err(anyhow::anyhow!("block lease expired or revoked"));
    };
    Ok(Some(dl))
}

#[inline]
fn is_retryable_publish_error(err: &PublishError) -> bool {
    matches!(
        err,
        PublishError::Timeout | PublishError::Disconnected | PublishError::Io(_)
    )
}

async fn enqueue_frozen(
    publisher: &Publisher,
    subject: &[u8],
    stream: &[u8],
    msg_id: &[u8],
    body: &Bytes,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
) -> Result<PublishTicket> {
    check_lease_authority(lease_guard)?;
    let hdr_bound = publisher.header_overhead_bound(subject.len(), stream.len(), msg_id.len());
    if body.len() <= INLINE_PAYLOAD_LIMIT {
        let needed = body.len().saturating_add(hdr_bound);
        loop {
            check_lease_authority(lease_guard)?;
            match publisher.enqueue_slice(subject, stream, None, msg_id, body) {
                Ok(ticket) => return Ok(ticket),
                Err(PublishError::QueueFull) => match publisher.wait_capacity(needed).await {
                    Ok(()) => {}
                    Err(PublishError::PayloadTooLarge) => break,
                    Err(err) => return Err(anyhow::Error::msg(err)),
                },
                Err(PublishError::PayloadTooLarge) => break,
                Err(err) => return Err(anyhow::Error::msg(err)),
            }
        }
    }
    loop {
        check_lease_authority(lease_guard)?;
        match publisher.enqueue(subject, stream, None, msg_id, body.clone()) {
            Ok(ticket) => return Ok(ticket),
            Err(PublishError::QueueFull) => {
                publisher
                    .wait_capacity(hdr_bound)
                    .await
                    .map_err(anyhow::Error::msg)?;
            }
            Err(err) => return Err(anyhow::Error::msg(err)),
        }
    }
}

async fn retry_front_or_fail(
    guard: &mut FailGuard<'_>,
    route: &Route,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    duplicate_window: Duration,
    err: PublishError,
) -> Result<()> {
    let front_ticket = guard.pending.front().expect("checked non-empty").ticket;
    guard.publisher.cancel(front_ticket);

    if !is_retryable_publish_error(&err) {
        return Err(anyhow::Error::msg(err));
    }
    check_lease_authority(lease_guard)?;

    let can_retry = {
        let item = guard.pending.front().expect("checked non-empty");
        item.attempts < MAX_PUBLISH_ATTEMPTS && item.first_enqueued_at.elapsed() < duplicate_window
    };
    if !can_retry {
        return Err(anyhow::Error::msg(err));
    }

    if matches!(err, PublishError::Disconnected | PublishError::Io(_)) {
        guard
            .publisher
            .reconnect()
            .await
            .map_err(anyhow::Error::msg)?;
        check_lease_authority(lease_guard)?;
    }

    let (body, msg_id, msg_id_len) = {
        let item = guard.pending.front().expect("checked non-empty");
        (item.body.clone(), item.msg_id, item.msg_id_len)
    };
    let ticket = enqueue_frozen(
        guard.publisher,
        route.subject_bytes(),
        stream.as_bytes(),
        &msg_id[..usize::from(msg_id_len)],
        &body,
        lease_guard,
    )
    .await?;

    let item = guard.pending.front_mut().expect("checked non-empty");
    item.ticket = ticket;
    item.enqueued_at = Instant::now();
    item.attempts = item.attempts.saturating_add(1);
    Ok(())
}

async fn wait_or_retry_oldest(
    guard: &mut FailGuard<'_>,
    route: &Route,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    duplicate_window: Duration,
) -> Result<Event> {
    loop {
        check_lease_authority(lease_guard)?;
        let (ticket, enqueued_at) = {
            let item = guard.pending.front().expect("checked non-empty");
            (item.ticket, item.enqueued_at)
        };
        let ack_dl = enqueued_at + guard.publisher.ack_timeout();
        let wait_dl = match lease_guard_deadline(lease_guard)? {
            Some(lease_dl) => ack_dl.min(lease_dl),
            None => ack_dl,
        };
        let ack_fut = std::future::poll_fn(|cx| guard.publisher.poll_ack(ticket, cx));
        let wait_res = tokio::time::timeout_at(wait_dl.into(), ack_fut).await;
        match wait_res {
            Ok(Ok(ack)) => {
                let item = guard.pending.pop_front().expect("checked non-empty");
                guard.stats.last_puback_latency_ns =
                    item.enqueued_at
                        .elapsed()
                        .as_nanos()
                        .min(u128::from(u64::MAX)) as u64;
                recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
                return Ok(Event::Stored {
                    sequence: ack.sequence,
                    points: item.points,
                });
            }
            Ok(Err(err)) => {
                retry_front_or_fail(guard, route, stream, lease_guard, duplicate_window, err)
                    .await?;
            }
            Err(_) => {
                check_lease_authority(lease_guard)?;
                retry_front_or_fail(
                    guard,
                    route,
                    stream,
                    lease_guard,
                    duplicate_window,
                    PublishError::Timeout,
                )
                .await?;
            }
        }
    }
}

async fn enqueue_batch(
    route: &Route,
    id_gen: &mut IngressIdGenerator,
    guard: &mut FailGuard<'_>,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
) -> Result<()> {
    check_lease_authority(lease_guard)?;
    let mut id_buf = [0u8; 32];
    let msg_id_len = id_gen.next_into(&mut id_buf).len();
    let msg_id_str = std::str::from_utf8(&id_buf[..msg_id_len]).expect("ASCII ingress ID");
    let emitted_ns = unix_nanos()?;
    let subject = route.subject_bytes();
    let stream_bytes = stream.as_bytes();
    let msg_id_bytes = &id_buf[..msg_id_len];

    let mut buf = guard
        .buf_pool
        .pop()
        .unwrap_or_else(|| BytesMut::with_capacity(guard.buf_cap));
    let points = guard
        .builder
        .finish_validated(route, msg_id_str, emitted_ns, &mut buf)
        .map_err(anyhow::Error::msg)?;
    let body = buf.freeze();

    let ticket = match enqueue_frozen(
        guard.publisher,
        subject,
        stream_bytes,
        msg_id_bytes,
        &body,
        lease_guard,
    )
    .await
    {
        Ok(t) => t,
        Err(err) => {
            guard.stats.dropped_points = guard.stats.dropped_points.saturating_add(points as u64);
            guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
            recycle_buffer(guard.buf_pool, body, guard.buf_cap);
            return Err(err);
        }
    };
    let now = Instant::now();
    guard.pending.push_back(PendingBatch {
        ticket,
        points,
        body,
        msg_id: id_buf,
        msg_id_len: msg_id_len as u8,
        enqueued_at: now,
        first_enqueued_at: now,
        attempts: 1,
    });
    Ok(())
}

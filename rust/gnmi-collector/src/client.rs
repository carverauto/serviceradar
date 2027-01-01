// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::{
    cell::Cell,
    collections::VecDeque,
    net::SocketAddr,
    pin::Pin,
    rc::Rc,
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use bytes::{Bytes, BytesMut};
use jetstream_push::{
    ConfirmedAck, INLINE_PAYLOAD_LIMIT, IngressIdGenerator, PublishError, PublishTicket, Publisher,
};
use tokio::time::{Sleep, timeout};
use tonic::transport::{Channel, ClientTlsConfig, Endpoint, Identity};

use crate::{
    batch::{BatchBuilder, BatchPushError, Route},
    config::{
        CapabilitiesModel, CapabilitiesReport, CompiledProfile, Event, FailGuard, LeafSelection,
        PendingBatch, SessionConfig, SmallStr, alloc_promoted_buf, build_request, count_samples,
        count_updates_in_frame, init_buf_pool, model_matches_interfaces, model_matches_qos,
        model_matches_transceiver, model_matches_wjh, recycle_buffer, sync_sleep, unix_nanos,
    },
    gnmi::{self, g_nmi_client::GNmiClient},
    grpc_frame::{GrpcAuthMetadata, GrpcFrameReader, open_subscribe_with_auth},
    leases::LeaseOwnershipMask,
    projection::{self, CompiledVisitOutcome, MAX_FRAME_BYTES, VisitOutcome},
};

const MAX_CONFIGURED_IN_FLIGHT: usize = 16;
const MAX_PUBLISH_ATTEMPTS: u8 = 3;
const MAX_QUEUED_EVENTS: usize = 256;
const LEASE_EXPIRY_JITTER_GUARD: Duration = Duration::from_millis(1);
const DEFAULT_DUPLICATE_WINDOW: Duration = Duration::from_secs(120);

#[inline]
pub(crate) fn is_fatal_publish_error(err: &PublishError) -> bool {
    matches!(
        err,
        PublishError::Protocol(
            "server rejected CONNECT"
                | "server rejected connection"
                | "server requires TLS"
                | "server does not support headers"
                | "invalid NKey seed or signature"
                | "missing server nonce for credentials authentication"
        )
    )
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum ReconnectOutcome {
    #[default]
    Cancelled,
    Ok,
    TransientErr,
    Fatal(&'static str),
}

/// Per-worker coalescing gate preventing cascading `Publisher::reconnect()` storms.
#[derive(Clone, Default)]
pub(crate) struct ReconnectGate {
    in_progress: Rc<Cell<bool>>,
    last_outcome: Rc<Cell<ReconnectOutcome>>,
    done: Rc<tokio::sync::Notify>,
}

struct ReconnectGuard<'a> {
    gate: &'a ReconnectGate,
    completed: bool,
}

impl Drop for ReconnectGuard<'_> {
    fn drop(&mut self) {
        if !self.completed {
            self.gate.last_outcome.set(ReconnectOutcome::Cancelled);
        }
        self.gate.in_progress.set(false);
        self.gate.done.notify_waiters();
    }
}

impl ReconnectGate {
    fn record_result(&self, guard: &mut ReconnectGuard<'_>, res: &Result<u64, PublishError>) {
        guard.completed = true;
        let outcome = match res {
            Ok(_) => ReconnectOutcome::Ok,
            Err(PublishError::Protocol(msg))
                if is_fatal_publish_error(&PublishError::Protocol(msg)) =>
            {
                ReconnectOutcome::Fatal(msg)
            }
            Err(_) => ReconnectOutcome::TransientErr,
        };
        self.last_outcome.set(outcome);
    }

    fn outcome_to_err(&self) -> PublishError {
        match self.last_outcome.get() {
            ReconnectOutcome::Fatal(msg) => PublishError::Protocol(msg),
            _ => PublishError::Disconnected,
        }
    }

    /// Reconnect `publisher` once for the caller's generation; concurrent waiters
    /// observing an active reconnect wait for it, propagate fatal errors, and may
    /// take leadership once if the previous leader was cancelled while still disconnected.
    pub(crate) async fn reconnect_for_generation(
        &self,
        publisher: &Publisher,
        ticket_gen: u64,
    ) -> Result<(), PublishError> {
        if self.in_progress.get() {
            self.done.notified().await;
            if publisher.is_connected() {
                return Ok(());
            }
            if let ReconnectOutcome::Fatal(msg) = self.last_outcome.get() {
                return Err(PublishError::Protocol(msg));
            }
            if matches!(self.last_outcome.get(), ReconnectOutcome::TransientErr) {
                return Err(self.outcome_to_err());
            }
            // If another follower grabbed leadership immediately after a cancellation, wait once more.
            if self.in_progress.get() {
                self.done.notified().await;
                return if publisher.is_connected() {
                    Ok(())
                } else {
                    Err(self.outcome_to_err())
                };
            }
        }
        if publisher.is_connected() && ticket_gen != publisher.generation() {
            return Ok(());
        }
        self.in_progress.set(true);
        let mut guard = ReconnectGuard {
            gate: self,
            completed: false,
        };
        let res = publisher.reconnect().await;
        self.record_result(&mut guard, &res);
        res.map(|_| ())
    }

    /// Attempt a single coalesced in-place reconnect on behalf of the worker loop.
    pub(crate) async fn reconnect_once(&self, publisher: &Publisher) -> Result<(), PublishError> {
        if publisher.is_connected() {
            return Ok(());
        }
        if self.in_progress.get() {
            self.done.notified().await;
            if publisher.is_connected() {
                return Ok(());
            }
            return Err(self.outcome_to_err());
        }
        self.in_progress.set(true);
        let mut guard = ReconnectGuard {
            gate: self,
            completed: false,
        };
        let res = publisher.reconnect().await;
        self.record_result(&mut guard, &res);
        res.map(|_| ())
    }
}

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
    let has_supported_encoding = crate::config::select_supported_encoding(&caps).is_some();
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
    let supported = has_supported_encoding && openconfig_interfaces_supported;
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
        error_detail: (!supported).then(|| {
            "target lacks supported encoding (PROTO/JSON_IETF/JSON) or openconfig-interfaces"
                .to_owned()
        }),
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
    completed_events: VecDeque<Event>,
    queued_events: VecDeque<Event>,
    buf_pool: Vec<BytesMut>,
    buf_cap: usize,
    deferred_frame: Option<(Bytes, usize)>,
    deferred_sync: bool,
    pending_gap: Option<Event>,
    lease_guard: Option<(Arc<LeaseOwnershipMask>, u16)>,
    reconnect_gate: Option<ReconnectGate>,
    flush_sleep: Pin<Box<Sleep>>,
    flush_armed_at: Option<Instant>,
    ack_sleep: Pin<Box<Sleep>>,
    ack_armed_at: Option<Instant>,
    lease_sleep: Pin<Box<Sleep>>,
    lease_armed_at: Option<Instant>,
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
            completed_events: VecDeque::new(),
            queued_events: VecDeque::new(),
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
            lease_guard: None,
            reconnect_gate: None,
            flush_sleep: Box::pin(tokio::time::sleep(Duration::ZERO)),
            flush_armed_at: None,
            ack_sleep: Box::pin(tokio::time::sleep(Duration::ZERO)),
            ack_armed_at: None,
            lease_sleep: Box::pin(tokio::time::sleep(Duration::ZERO)),
            lease_armed_at: None,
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
            let encoding = profile.negotiate_capabilities(&caps)?;
            let sub_req = profile.build_subscribe_request_with_encoding(encoding);
            open_subscribe_with_auth(channel, sub_req, MAX_FRAME_BYTES, auth).await
        })
        .await
        .context("gNMI session setup timed out")??;

        let buf_cap = profile.batch.max_bytes.max(Route::MAX_BATCH_BYTES);
        let buf_pool = init_buf_pool(buf_cap, profile.max_in_flight);
        let max_in_flight = profile.max_in_flight;
        let has_on_change = profile.has_on_change;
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
            completed_events: VecDeque::new(),
            queued_events: VecDeque::with_capacity(if has_on_change {
                MAX_QUEUED_EVENTS
            } else {
                0
            }),
            buf_pool,
            buf_cap,
            deferred_frame: None,
            deferred_sync: false,
            pending_gap: None,
            lease_guard: None,
            reconnect_gate: None,
            flush_sleep: Box::pin(tokio::time::sleep(Duration::ZERO)),
            flush_armed_at: None,
            ack_sleep: Box::pin(tokio::time::sleep(Duration::ZERO)),
            ack_armed_at: None,
            lease_sleep: Box::pin(tokio::time::sleep(Duration::ZERO)),
            lease_armed_at: None,
            duplicate_window: DEFAULT_DUPLICATE_WINDOW,
            stats: SessionStats::default(),
        })
    }

    pub fn set_lease_guard(&mut self, lease_mask: Arc<LeaseOwnershipMask>, block_id: u16) {
        self.lease_guard = Some((lease_mask, block_id));
    }

    pub(crate) fn set_reconnect_gate(&mut self, gate: ReconnectGate) {
        self.reconnect_gate = Some(gate);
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
        self.completed_events.clear();
        self.queued_events.clear();
        let mut unconfirmed = self.builder.len();
        self.builder.clear();
        while let Some(item) = self.pending.pop_front() {
            if item.confirmed.is_none() {
                unconfirmed = unconfirmed.saturating_add(item.points);
            }
            if let Some(ticket) = item.ticket {
                publisher.cancel(ticket);
            }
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
        self.step_inner(publisher, stream, true).await
    }

    /// Advance the session when the caller (`drive_subscription_with_credentials`)
    /// already maintains a hoisted `lease_sleep` timer covering this future.
    pub(crate) async fn step_managed(
        &mut self,
        publisher: &Publisher,
        stream: &str,
    ) -> Result<Event> {
        self.step_inner(publisher, stream, false).await
    }

    async fn step_inner(
        &mut self,
        publisher: &Publisher,
        stream: &str,
        manage_lease_timer: bool,
    ) -> Result<Event> {
        check_lease_authority(&self.lease_guard, Instant::now())?;
        if self.frames.is_some() {
            if let Some(ev) = self.completed_events.pop_front() {
                return Ok(ev);
            }
            if self.pending.is_empty()
                && let Some(ev) = self.queued_events.pop_front()
            {
                if self.queued_events.is_empty()
                    && self.queued_events.capacity() > MAX_QUEUED_EVENTS * 2
                {
                    self.queued_events.shrink_to(MAX_QUEUED_EVENTS);
                }
                return Ok(ev);
            }
        }
        let mut frames = self.frames.take().context("gNMI session closed")?;
        let max_in_flight = self.max_in_flight.min(publisher.capacity().max(1));
        let lease_guard = &self.lease_guard;
        let reconnect_gate = self.reconnect_gate.as_ref();
        let duplicate_window = self.duplicate_window;
        let mut guard = FailGuard {
            pending: &mut self.pending,
            completed_events: &mut self.completed_events,
            builder: &mut self.builder,
            stats: &mut self.stats,
            buf_pool: &mut self.buf_pool,
            buf_cap: self.buf_cap,
            publisher,
            generation: &mut self.generation,
            armed: true,
        };

        let event = 'step: loop {
            if let Some(ev) = guard.completed_events.pop_front() {
                break 'step ev;
            }
            if let Some(item) = guard.pending.pop_front_if(|p| p.confirmed.is_some()) {
                let ack = item.confirmed.expect("checked some");
                recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
                break 'step Event::Stored {
                    sequence: ack.sequence,
                    points: item.points,
                };
            }
            let now = Instant::now();
            let lease_dl = lease_guard_deadline_at(lease_guard, now)?;
            if has_pending_to_reenqueue(&guard) {
                reenqueue_pending_fifo(
                    &mut guard,
                    &self.route,
                    stream,
                    lease_guard,
                    reconnect_gate,
                    duplicate_window,
                )
                .await?;
                continue 'step;
            }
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
                    lease_guard,
                    reconnect_gate,
                    duplicate_window,
                )
                .await?;
                break 'step ev;
            }
            if let Some(ev) = self.queued_events.pop_front() {
                if self.queued_events.is_empty()
                    && self.queued_events.capacity() > MAX_QUEUED_EVENTS * 2
                {
                    self.queued_events.shrink_to(MAX_QUEUED_EVENTS);
                }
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

            let mut is_atomic = false;
            let (
                started_empty,
                cp,
                ev_cp,
                mut outcome_sync,
                mut deferred_owned,
                mut push_err,
                event_full_idx,
                batch_received_ns,
                batch_received_inst,
            ) = if let Some((df, start_idx)) = self.deferred_frame.take() {
                let started_empty = guard.builder.is_empty();
                let (batch_received_ns, batch_received_inst) = if started_empty {
                    (unix_nanos()?, now)
                } else {
                    (0, guard.builder.first_instant().expect("non-empty batch"))
                };
                let cp = guard.builder.begin_group();
                let ev_cp = self.queued_events.len();
                let mut push_err: Option<(usize, BatchPushError)> = None;
                let mut event_full_idx: Option<usize> = None;
                let outcome_sync = project_frame_slice(
                    &df,
                    self.compiled_profile.as_ref(),
                    self.legacy_leaves,
                    start_idx,
                    &mut is_atomic,
                    guard.builder,
                    &mut self.queued_events,
                    false,
                    batch_received_ns,
                    batch_received_inst,
                    &mut push_err,
                    &mut event_full_idx,
                );
                let deferred_owned = (push_err.is_some() || event_full_idx.is_some()).then_some(df);
                (
                    started_empty,
                    cp,
                    ev_cp,
                    outcome_sync,
                    deferred_owned,
                    push_err,
                    event_full_idx,
                    batch_received_ns,
                    batch_received_inst,
                )
            } else {
                let flush_dl = guard
                    .builder
                    .first_instant()
                    .map(|inst| inst + guard.builder.max_age());
                sync_sleep(
                    self.flush_sleep.as_mut(),
                    &mut self.flush_armed_at,
                    flush_dl,
                );
                let ack_info = guard.pending.front().and_then(|p| {
                    p.ticket
                        .map(|t| (t, p.enqueued_at + publisher.ack_timeout()))
                });
                let ack_ticket = ack_info.map(|(ticket, _)| ticket);
                sync_sleep(
                    self.ack_sleep.as_mut(),
                    &mut self.ack_armed_at,
                    ack_info.map(|(_, dl)| dl),
                );
                if manage_lease_timer {
                    sync_sleep(
                        self.lease_sleep.as_mut(),
                        &mut self.lease_armed_at,
                        lease_dl,
                    );
                }

                #[allow(clippy::large_enum_variant)]
                enum SelectWake {
                    LeaseFired,
                    AckReady(Result<jetstream_push::ConfirmedAck, PublishError>),
                    AckTimeout,
                    FlushTimeout,
                    FrameArrived {
                        started_empty: bool,
                        cp: crate::batch::BatchCheckpoint,
                        ev_cp: usize,
                        outcome_sync: std::result::Result<bool, &'static str>,
                        push_err: Option<(usize, BatchPushError)>,
                        event_full_idx: Option<usize>,
                        batch_received_ns: u64,
                        batch_received_inst: Instant,
                    },
                }
                let wake = tokio::select! {
                    biased;
                    _ = self.lease_sleep.as_mut(), if manage_lease_timer && self.lease_armed_at.is_some() => {
                        self.lease_armed_at = None;
                        if let Some(ticket) = ack_ticket {
                            publisher.release_owner(ticket);
                        }
                        SelectWake::LeaseFired
                    }
                    ack = std::future::poll_fn(|cx| publisher.poll_ack(ack_ticket.expect("checked"), cx)),
                        if ack_ticket.is_some() => {
                        SelectWake::AckReady(ack)
                    }
                    _ = self.ack_sleep.as_mut(), if self.ack_armed_at.is_some() => {
                        self.ack_armed_at = None;
                        SelectWake::AckTimeout
                    }
                    res = frames.next_slice() => {
                        if let Some(ticket) = ack_ticket {
                            publisher.release_owner(ticket);
                        }
                        match res? {
                            Some(slice) => {
                                let started_empty = guard.builder.is_empty();
                                let (batch_received_ns, batch_received_inst) = if started_empty {
                                    (unix_nanos()?, Instant::now())
                                } else {
                                    (0, guard.builder.first_instant().expect("non-empty batch"))
                                };
                                let cp = guard.builder.begin_group();
                                let ev_cp = self.queued_events.len();
                                let mut push_err: Option<(usize, BatchPushError)> = None;
                                let mut event_full_idx: Option<usize> = None;
                                let outcome_sync = project_frame_slice(
                                    slice,
                                    self.compiled_profile.as_ref(),
                                    self.legacy_leaves,
                                    0,
                                    &mut is_atomic,
                                    guard.builder,
                                    &mut self.queued_events,
                                    false,
                                    batch_received_ns,
                                    batch_received_inst,
                                    &mut push_err,
                                    &mut event_full_idx,
                                );
                                SelectWake::FrameArrived {
                                    started_empty,
                                    cp,
                                    ev_cp,
                                    outcome_sync,
                                    push_err,
                                    event_full_idx,
                                    batch_received_ns,
                                    batch_received_inst,
                                }
                            }
                            None => return Err(anyhow::anyhow!("gNMI stream ended")),
                        }
                    }
                    _ = self.flush_sleep.as_mut(), if self.flush_armed_at.is_some() => {
                        self.flush_armed_at = None;
                        if let Some(ticket) = ack_ticket {
                            publisher.release_owner(ticket);
                        }
                        SelectWake::FlushTimeout
                    }
                };
                match wake {
                    SelectWake::LeaseFired => {
                        let check_now = Instant::now();
                        match lease_guard_deadline_at(lease_guard, check_now)? {
                            None => return Err(anyhow::anyhow!("block lease expired")),
                            Some(dl)
                                if dl.saturating_duration_since(check_now)
                                    <= LEASE_EXPIRY_JITTER_GUARD =>
                            {
                                return Err(anyhow::anyhow!("block lease expired"));
                            }
                            Some(_) => continue 'step,
                        }
                    }
                    SelectWake::AckReady(Ok(ack)) => {
                        let item = guard.pending.pop_front().expect("checked non-empty");
                        guard.stats.last_puback_latency_ns =
                            item.enqueued_at
                                .elapsed()
                                .as_nanos()
                                .min(u128::from(u64::MAX)) as u64;
                        recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
                        break 'step Event::Stored {
                            sequence: ack.sequence,
                            points: item.points,
                        };
                    }
                    SelectWake::AckReady(Err(err)) => {
                        retry_front_or_fail(
                            &mut guard,
                            &self.route,
                            stream,
                            lease_guard,
                            reconnect_gate,
                            duplicate_window,
                            err,
                        )
                        .await?;
                        continue 'step;
                    }
                    SelectWake::AckTimeout => {
                        retry_front_or_fail(
                            &mut guard,
                            &self.route,
                            stream,
                            lease_guard,
                            reconnect_gate,
                            duplicate_window,
                            PublishError::Timeout,
                        )
                        .await?;
                        continue 'step;
                    }
                    SelectWake::FlushTimeout => {
                        check_lease_authority(lease_guard, Instant::now())?;
                        enqueue_batch(
                            &self.route,
                            &mut self.id_gen,
                            &mut guard,
                            stream,
                            lease_guard,
                            reconnect_gate,
                            duplicate_window,
                        )
                        .await?;
                        let ev = wait_or_retry_oldest(
                            &mut guard,
                            &self.route,
                            stream,
                            lease_guard,
                            reconnect_gate,
                            duplicate_window,
                        )
                        .await?;
                        break 'step ev;
                    }
                    SelectWake::FrameArrived {
                        started_empty,
                        cp,
                        ev_cp,
                        outcome_sync,
                        push_err,
                        event_full_idx,
                        batch_received_ns,
                        batch_received_inst,
                    } => {
                        let deferred_owned = (push_err.is_some() || event_full_idx.is_some())
                            .then(|| frames.current_bytes());
                        (
                            started_empty,
                            cp,
                            ev_cp,
                            outcome_sync,
                            deferred_owned,
                            push_err,
                            event_full_idx,
                            batch_received_ns,
                            batch_received_inst,
                        )
                    }
                }
            };

            if let Some(ev_idx) = event_full_idx {
                let frame = deferred_owned.expect("populated when event_full_idx is Some");
                if !is_atomic {
                    self.deferred_frame = Some((frame, ev_idx));
                    continue 'step;
                }
                guard.builder.rollback_group(cp);
                self.queued_events.truncate(ev_cp);
                if ev_cp > 0 {
                    self.deferred_frame = Some((frame, 0));
                    continue 'step;
                }
                let mut retry_event_full = None;
                push_err = None;
                outcome_sync = project_frame_slice(
                    &frame,
                    self.compiled_profile.as_ref(),
                    self.legacy_leaves,
                    0,
                    &mut is_atomic,
                    guard.builder,
                    &mut self.queued_events,
                    true,
                    batch_received_ns,
                    batch_received_inst,
                    &mut push_err,
                    &mut retry_event_full,
                );
                deferred_owned = push_err.is_some().then_some(frame);
            }

            if let Some((err_idx, err)) = push_err {
                let frame = deferred_owned.expect("populated when push_err is Some");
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
                                lease_guard,
                                reconnect_gate,
                                duplicate_window,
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
                                    lease_guard,
                                    reconnect_gate,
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
                                lease_guard,
                                reconnect_gate,
                                duplicate_window,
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
                                    lease_guard,
                                    reconnect_gate,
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
                        lease_guard,
                        reconnect_gate,
                        duplicate_window,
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
                    lease_guard,
                    reconnect_gate,
                    duplicate_window,
                )
                .await?;
            }
        };

        guard.armed = false;
        self.frames = Some(frames);
        Ok(event)
    }
}

#[allow(clippy::too_many_arguments)]
fn project_frame_slice(
    frame: &[u8],
    compiled_profile: Option<&CompiledProfile>,
    legacy_leaves: LeafSelection,
    start_idx: usize,
    is_atomic: &mut bool,
    builder: &mut BatchBuilder,
    queued_events: &mut VecDeque<Event>,
    allow_event_overflow: bool,
    batch_received_ns: u64,
    batch_received_inst: Instant,
    push_err: &mut Option<(usize, BatchPushError)>,
    event_full_idx: &mut Option<usize>,
) -> std::result::Result<bool, &'static str> {
    if let Some(compiled) = compiled_profile {
        let outcome = projection::visit_compiled_from(
            frame,
            compiled,
            start_idx,
            is_atomic,
            &mut |idx, sample| {
                if let Err(err) = builder.push_mapped_validated_at(
                    &sample,
                    batch_received_ns,
                    batch_received_inst,
                ) {
                    *push_err = Some((idx, err));
                    return Err("batch push deferred");
                }
                Ok(())
            },
            &mut |idx, ev| {
                if !allow_event_overflow && queued_events.len() >= MAX_QUEUED_EVENTS {
                    *event_full_idx = Some(idx);
                    return Err("event queue deferred");
                }
                let value = match ev.value {
                    projection::EventValue::Text(s) => SmallStr::from_text(s),
                    projection::EventValue::Uint64(u) => SmallStr::from_u64(u),
                    projection::EventValue::Bool(b) => SmallStr::from_bool(b),
                };
                let mut attrs = [
                    ("", SmallStr::empty()),
                    ("", SmallStr::empty()),
                    ("", SmallStr::empty()),
                    ("", SmallStr::empty()),
                ];
                let src_attrs = ev.attrs();
                for (dst, &(k, v)) in attrs.iter_mut().zip(src_attrs.iter()) {
                    *dst = (k, SmallStr::from_text(v));
                }
                queued_events.push_back(Event::NotificationEvent {
                    kind: ev.kind,
                    timestamp_ns: ev.timestamp_ns,
                    value,
                    attrs,
                    attr_len: src_attrs.len() as u8,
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
        let outcome = projection::visit_from(frame, start_idx, is_atomic, &mut |idx, sample| {
            if !legacy_leaves.allows(sample.leaf) {
                return Err("unrequested leaf");
            }
            if let Err(err) =
                builder.push_validated_at(sample, batch_received_ns, batch_received_inst)
            {
                *push_err = Some((idx, err));
                return Err("batch push deferred");
            }
            Ok(())
        });
        match outcome {
            Ok(VisitOutcome::Sync) => Ok(true),
            Ok(VisitOutcome::Samples { .. }) => Ok(false),
            Err(e) => Err(e),
        }
    }
}

#[inline]
fn check_lease_authority(
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    now: Instant,
) -> Result<()> {
    if let Some((mask, block_id)) = lease_guard
        && !mask.holds_at(*block_id, now)
    {
        return Err(anyhow::anyhow!("block lease expired or revoked"));
    }
    Ok(())
}

#[inline]
fn lease_guard_deadline_at(
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    now: Instant,
) -> Result<Option<Instant>> {
    let Some((mask, block_id)) = lease_guard else {
        return Ok(None);
    };
    let Some(dl) = mask.deadline_at(*block_id, now) else {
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

struct ReleaseOwnerGuard<'a> {
    publisher: &'a Publisher,
    ticket: PublishTicket,
    armed: bool,
}

impl Drop for ReleaseOwnerGuard<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.publisher.release_owner(self.ticket);
        }
    }
}

enum WaitCapOutcome {
    Ready,
    PayloadTooLarge,
}

async fn wait_capacity_or_drain_ack(
    guard: &mut FailGuard<'_>,
    needed: usize,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
) -> Result<WaitCapOutcome> {
    let lease_dl = lease_guard_deadline_at(lease_guard, Instant::now())?;
    let cur_gen = guard.publisher.generation();
    let ack_target = guard.pending.iter().enumerate().find_map(|(idx, item)| {
        item.ticket
            .filter(|t| t.generation == cur_gen)
            .map(|t| (idx, t))
    });
    let publisher = guard.publisher;
    let lease_sleep = tokio::time::sleep_until(lease_dl.unwrap_or_else(Instant::now).into());
    tokio::pin!(lease_sleep);

    let Some((ack_idx, ticket)) = ack_target else {
        let cap = tokio::select! {
            biased;
            _ = &mut lease_sleep, if lease_dl.is_some() => {
                let check_now = Instant::now();
                if let Some(dl) = lease_guard_deadline_at(lease_guard, check_now)?
                    && dl.saturating_duration_since(check_now) <= LEASE_EXPIRY_JITTER_GUARD
                {
                    return Err(anyhow::anyhow!("block lease expired"));
                }
                return Ok(WaitCapOutcome::Ready);
            }
            res = publisher.wait_capacity(needed) => res,
        };
        return match cap {
            Ok(()) => Ok(WaitCapOutcome::Ready),
            Err(PublishError::PayloadTooLarge) => Ok(WaitCapOutcome::PayloadTooLarge),
            Err(err) => Err(anyhow::Error::new(err)),
        };
    };

    enum WaitWake {
        LeaseFired,
        Ack(std::result::Result<ConfirmedAck, PublishError>),
        Cap(std::result::Result<(), PublishError>),
    }

    let mut owner_guard = ReleaseOwnerGuard {
        publisher,
        ticket,
        armed: true,
    };
    let wake = tokio::select! {
        biased;
        _ = &mut lease_sleep, if lease_dl.is_some() => WaitWake::LeaseFired,
        res = std::future::poll_fn(|cx| publisher.poll_ack(ticket, cx)) => {
            owner_guard.armed = false;
            WaitWake::Ack(res)
        }
        res = publisher.wait_capacity(needed) => WaitWake::Cap(res),
    };
    drop(owner_guard);

    match wake {
        WaitWake::LeaseFired => {
            let check_now = Instant::now();
            if let Some(dl) = lease_guard_deadline_at(lease_guard, check_now)?
                && dl.saturating_duration_since(check_now) <= LEASE_EXPIRY_JITTER_GUARD
            {
                return Err(anyhow::anyhow!("block lease expired"));
            }
            Ok(WaitCapOutcome::Ready)
        }
        WaitWake::Cap(Ok(())) => Ok(WaitCapOutcome::Ready),
        WaitWake::Cap(Err(PublishError::PayloadTooLarge)) => Ok(WaitCapOutcome::PayloadTooLarge),
        WaitWake::Cap(Err(err)) => Err(anyhow::Error::new(err)),
        WaitWake::Ack(Ok(ack)) => {
            if ack_idx == 0 {
                let item = guard.pending.pop_front().expect("checked non-empty");
                guard.stats.last_puback_latency_ns =
                    item.enqueued_at
                        .elapsed()
                        .as_nanos()
                        .min(u128::from(u64::MAX)) as u64;
                recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
                guard.completed_events.push_back(Event::Stored {
                    sequence: ack.sequence,
                    points: item.points,
                });
            } else {
                let item = &mut guard.pending[ack_idx];
                guard.stats.last_puback_latency_ns =
                    item.enqueued_at
                        .elapsed()
                        .as_nanos()
                        .min(u128::from(u64::MAX)) as u64;
                item.ticket = None;
                item.confirmed = Some(ack);
            }
            Ok(WaitCapOutcome::Ready)
        }
        WaitWake::Ack(Err(err)) => {
            guard.pending[ack_idx].ticket = None;
            Err(anyhow::Error::new(err))
        }
    }
}

async fn enqueue_frozen(
    guard: &mut FailGuard<'_>,
    subject: &[u8],
    stream: &[u8],
    msg_id: &[u8],
    body: &Bytes,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
) -> Result<PublishTicket> {
    check_lease_authority(lease_guard, Instant::now())?;
    let hdr_bound =
        guard
            .publisher
            .header_overhead_bound(subject.len(), stream.len(), msg_id.len());
    if body.len() <= INLINE_PAYLOAD_LIMIT {
        let needed = body.len().saturating_add(hdr_bound);
        loop {
            check_lease_authority(lease_guard, Instant::now())?;
            match guard
                .publisher
                .enqueue_slice(subject, stream, None, msg_id, body)
            {
                Ok(ticket) => return Ok(ticket),
                Err(PublishError::QueueFull) => {
                    match wait_capacity_or_drain_ack(guard, needed, lease_guard).await? {
                        WaitCapOutcome::Ready => {}
                        WaitCapOutcome::PayloadTooLarge => break,
                    }
                }
                Err(PublishError::PayloadTooLarge) => break,
                Err(err) => return Err(anyhow::Error::new(err)),
            }
        }
    }
    loop {
        check_lease_authority(lease_guard, Instant::now())?;
        match guard
            .publisher
            .enqueue(subject, stream, None, msg_id, body.clone())
        {
            Ok(ticket) => return Ok(ticket),
            Err(PublishError::QueueFull) => {
                if matches!(
                    wait_capacity_or_drain_ack(guard, hdr_bound, lease_guard).await?,
                    WaitCapOutcome::PayloadTooLarge
                ) {
                    return Err(anyhow::Error::new(PublishError::PayloadTooLarge));
                }
            }
            Err(err) => return Err(anyhow::Error::new(err)),
        }
    }
}

fn has_pending_to_reenqueue(guard: &FailGuard<'_>) -> bool {
    let cur_gen = guard.publisher.generation();
    guard
        .pending
        .iter()
        .any(|p| p.confirmed.is_none() && p.ticket.is_none_or(|t| t.generation != cur_gen))
}

fn cancel_stale_pending_entries(guard: &mut FailGuard<'_>, max_stale_gen: u64) {
    for item in guard.pending.iter_mut() {
        if let Some(t) = item.ticket
            && t.generation <= max_stale_gen
        {
            guard.publisher.cancel(t);
            item.ticket = None;
        }
    }
}

async fn reconnect_once_for_gen(
    publisher: &Publisher,
    reconnect_gate: Option<&ReconnectGate>,
    stale_gen: u64,
) -> Result<()> {
    if let Some(gate) = reconnect_gate {
        gate.reconnect_for_generation(publisher, stale_gen)
            .await
            .map_err(anyhow::Error::new)
    } else if stale_gen == publisher.generation() {
        publisher
            .reconnect()
            .await
            .map(|_| ())
            .map_err(anyhow::Error::new)
    } else {
        publisher.wait_reconnecting().await;
        Ok(())
    }
}

async fn reenqueue_pending_fifo(
    guard: &mut FailGuard<'_>,
    route: &Route,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    reconnect_gate: Option<&ReconnectGate>,
    duplicate_window: Duration,
) -> Result<()> {
    let mut reconnect_attempts = 0u8;
    loop {
        let cur_gen = guard.publisher.generation();
        // Cancel every stale-generation ticket BEFORE re-enqueuing any entry so we
        // never hold stale slots or enqueue a newer batch ahead of an older one.
        for item in guard.pending.iter_mut() {
            if let Some(t) = item.ticket
                && t.generation != cur_gen
            {
                guard.publisher.cancel(t);
                item.ticket = None;
            }
        }
        if !guard.publisher.is_connected() {
            guard.publisher.wait_reconnecting().await;
            if guard.publisher.is_connected() {
                continue;
            }
            check_lease_authority(lease_guard, Instant::now())?;
            if reconnect_gate.is_none()
                || reconnect_attempts >= MAX_PUBLISH_ATTEMPTS
                || guard.pending.iter().any(|p| {
                    p.confirmed.is_none()
                        && p.ticket.is_none()
                        && (p.attempts >= MAX_PUBLISH_ATTEMPTS
                            || p.first_enqueued_at.elapsed() >= duplicate_window)
                })
            {
                return Err(anyhow::Error::new(PublishError::Disconnected));
            }
            reconnect_attempts = reconnect_attempts.saturating_add(1);
            reconnect_once_for_gen(guard.publisher, reconnect_gate, cur_gen).await?;
            continue;
        }
        let mut restarted = false;
        while let Some(idx) = guard
            .pending
            .iter()
            .position(|p| p.confirmed.is_none() && p.ticket.is_none())
        {
            check_lease_authority(lease_guard, Instant::now())?;
            let (body, msg_id, msg_id_len, attempts, first_enqueued_at) = {
                let item = &guard.pending[idx];
                (
                    item.body.clone(),
                    item.msg_id,
                    item.msg_id_len,
                    item.attempts,
                    item.first_enqueued_at,
                )
            };
            if attempts >= MAX_PUBLISH_ATTEMPTS || first_enqueued_at.elapsed() >= duplicate_window {
                return Err(anyhow::Error::new(PublishError::Disconnected));
            }
            let ticket = match enqueue_frozen(
                guard,
                route.subject_bytes(),
                stream.as_bytes(),
                &msg_id[..usize::from(msg_id_len)],
                &body,
                lease_guard,
            )
            .await
            {
                Ok(t) => t,
                Err(err) => {
                    let is_disconnect = err.downcast_ref::<PublishError>().is_some_and(|e| {
                        matches!(e, PublishError::Disconnected | PublishError::Io(_))
                    });
                    if is_disconnect {
                        let cur_after = guard.publisher.generation();
                        let (new_attempts, elapsed) = {
                            let cur_idx = guard
                                .pending
                                .iter()
                                .position(|p| p.confirmed.is_none() && p.ticket.is_none())
                                .expect("pending entry remains until ticketed");
                            let item = &mut guard.pending[cur_idx];
                            item.attempts = item.attempts.saturating_add(1);
                            (item.attempts, item.first_enqueued_at.elapsed())
                        };
                        cancel_stale_pending_entries(guard, cur_after.max(cur_gen));
                        if new_attempts >= MAX_PUBLISH_ATTEMPTS || elapsed >= duplicate_window {
                            return Err(err);
                        }
                        if reconnect_gate.is_none()
                            && cur_after != cur_gen
                            && !guard.publisher.is_connected()
                        {
                            return Err(err);
                        }
                        reconnect_once_for_gen(guard.publisher, reconnect_gate, cur_gen).await?;
                        restarted = true;
                        break;
                    }
                    return Err(err);
                }
            };
            let cur_idx = guard
                .pending
                .iter()
                .position(|p| p.confirmed.is_none() && p.ticket.is_none())
                .expect("pending entry remains until ticketed");
            let item = &mut guard.pending[cur_idx];
            item.ticket = Some(ticket);
            item.enqueued_at = Instant::now();
            item.attempts = item.attempts.saturating_add(1);
        }
        if !restarted {
            return Ok(());
        }
    }
}

async fn retry_front_or_fail(
    guard: &mut FailGuard<'_>,
    route: &Route,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    reconnect_gate: Option<&ReconnectGate>,
    duplicate_window: Duration,
    err: PublishError,
) -> Result<()> {
    let front_ticket = guard
        .pending
        .front_mut()
        .expect("checked non-empty")
        .ticket
        .take();
    if let Some(t) = front_ticket {
        guard.publisher.cancel(t);
    }

    let is_disconnect = matches!(err, PublishError::Disconnected | PublishError::Io(_));
    let stale_gen = front_ticket
        .map(|t| t.generation)
        .unwrap_or_else(|| guard.publisher.generation());
    if is_disconnect {
        // Free every stale-generation SlotTable slot BEFORE reconnecting or re-enqueuing
        // to eliminate head-of-line self-deadlock and preserve strict FIFO publish order.
        cancel_stale_pending_entries(guard, stale_gen);
    }

    if !is_retryable_publish_error(&err) {
        return Err(anyhow::Error::new(err));
    }
    check_lease_authority(lease_guard, Instant::now())?;

    let can_retry = {
        let item = guard.pending.front().expect("checked non-empty");
        item.attempts < MAX_PUBLISH_ATTEMPTS && item.first_enqueued_at.elapsed() < duplicate_window
    };
    if !can_retry {
        return Err(anyhow::Error::new(err));
    }

    if is_disconnect {
        reconnect_once_for_gen(guard.publisher, reconnect_gate, stale_gen).await?;
        check_lease_authority(lease_guard, Instant::now())?;
        return reenqueue_pending_fifo(
            guard,
            route,
            stream,
            lease_guard,
            reconnect_gate,
            duplicate_window,
        )
        .await;
    }

    let (body, msg_id, msg_id_len) = {
        let item = guard.pending.front().expect("checked non-empty");
        (item.body.clone(), item.msg_id, item.msg_id_len)
    };
    let pre_gen = guard.publisher.generation();
    let ticket = match enqueue_frozen(
        guard,
        route.subject_bytes(),
        stream.as_bytes(),
        &msg_id[..usize::from(msg_id_len)],
        &body,
        lease_guard,
    )
    .await
    {
        Ok(t) => t,
        Err(enqueue_err) => {
            let is_dc = enqueue_err
                .downcast_ref::<PublishError>()
                .is_some_and(|e| matches!(e, PublishError::Disconnected | PublishError::Io(_)));
            if is_dc {
                let cur_after = guard.publisher.generation();
                cancel_stale_pending_entries(guard, cur_after.max(pre_gen));
                reconnect_once_for_gen(guard.publisher, reconnect_gate, pre_gen).await?;
                check_lease_authority(lease_guard, Instant::now())?;
                return reenqueue_pending_fifo(
                    guard,
                    route,
                    stream,
                    lease_guard,
                    reconnect_gate,
                    duplicate_window,
                )
                .await;
            }
            return Err(enqueue_err);
        }
    };

    let item = guard.pending.front_mut().expect("checked non-empty");
    item.ticket = Some(ticket);
    item.enqueued_at = Instant::now();
    item.attempts = item.attempts.saturating_add(1);
    Ok(())
}

async fn wait_or_retry_oldest(
    guard: &mut FailGuard<'_>,
    route: &Route,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    reconnect_gate: Option<&ReconnectGate>,
    duplicate_window: Duration,
) -> Result<Event> {
    loop {
        if let Some(ev) = guard.completed_events.pop_front() {
            return Ok(ev);
        }
        if let Some(item) = guard.pending.pop_front_if(|p| p.confirmed.is_some()) {
            let ack = item.confirmed.expect("checked some");
            recycle_buffer(guard.buf_pool, item.body, guard.buf_cap);
            return Ok(Event::Stored {
                sequence: ack.sequence,
                points: item.points,
            });
        }
        let now = Instant::now();
        let lease_dl = lease_guard_deadline_at(lease_guard, now)?;
        if has_pending_to_reenqueue(guard) {
            reenqueue_pending_fifo(
                guard,
                route,
                stream,
                lease_guard,
                reconnect_gate,
                duplicate_window,
            )
            .await?;
            continue;
        }
        let (ticket, enqueued_at) = {
            let item = guard.pending.front().expect("checked non-empty");
            (item.ticket.expect("re-enqueued above"), item.enqueued_at)
        };
        let ack_dl = enqueued_at + guard.publisher.ack_timeout();
        let wait_dl = match lease_dl {
            Some(ldl) => ack_dl.min(ldl),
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
                retry_front_or_fail(
                    guard,
                    route,
                    stream,
                    lease_guard,
                    reconnect_gate,
                    duplicate_window,
                    err,
                )
                .await?;
            }
            Err(_) => {
                guard.publisher.release_owner(ticket);
                let check_now = Instant::now();
                if let Some(ldl) = lease_guard_deadline_at(lease_guard, check_now)?
                    && ldl.saturating_duration_since(check_now) <= LEASE_EXPIRY_JITTER_GUARD
                {
                    return Err(anyhow::anyhow!("block lease expired"));
                }
                if check_now < ack_dl {
                    continue;
                }
                retry_front_or_fail(
                    guard,
                    route,
                    stream,
                    lease_guard,
                    reconnect_gate,
                    duplicate_window,
                    PublishError::Timeout,
                )
                .await?;
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn enqueue_batch(
    route: &Route,
    id_gen: &mut IngressIdGenerator,
    guard: &mut FailGuard<'_>,
    stream: &str,
    lease_guard: &Option<(Arc<LeaseOwnershipMask>, u16)>,
    reconnect_gate: Option<&ReconnectGate>,
    duplicate_window: Duration,
) -> Result<()> {
    check_lease_authority(lease_guard, Instant::now())?;
    if has_pending_to_reenqueue(guard) {
        reenqueue_pending_fifo(
            guard,
            route,
            stream,
            lease_guard,
            reconnect_gate,
            duplicate_window,
        )
        .await?;
    }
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
        .unwrap_or_else(|| alloc_promoted_buf(guard.buf_cap));
    // JetStream deduplicates message IDs across the entire metrics stream.
    let mut dom_id = [0u8; 32];
    let mut dom_id_len = 0usize;
    let dom = if guard.builder.has_optical_metrics() {
        dom_id_len = id_gen.next_into(&mut dom_id).len();
        let dom_id_str = std::str::from_utf8(&dom_id[..dom_id_len]).expect("ASCII ingress ID");
        let mut dom_buf = guard
            .buf_pool
            .pop()
            .unwrap_or_else(|| alloc_promoted_buf(guard.buf_cap));
        match guard
            .builder
            .optical_batch(route, dom_id_str, emitted_ns, &mut dom_buf)
        {
            Ok(true) => Some(dom_buf.freeze()),
            Ok(false) => {
                dom_buf.clear();
                if guard.buf_pool.len() < guard.buf_pool.capacity() {
                    guard.buf_pool.push(dom_buf);
                }
                None
            }
            Err(err) => {
                dom_buf.clear();
                if guard.buf_pool.len() < guard.buf_pool.capacity() {
                    guard.buf_pool.push(dom_buf);
                }
                buf.clear();
                if guard.buf_pool.len() < guard.buf_pool.capacity() {
                    guard.buf_pool.push(buf);
                }
                return Err(anyhow::Error::msg(err));
            }
        }
    } else {
        None
    };
    let points = match guard
        .builder
        .finish_validated(route, msg_id_str, emitted_ns, &mut buf)
    {
        Ok(points) => points,
        Err(err) => {
            if let Some(dom) = dom {
                recycle_buffer(guard.buf_pool, dom, guard.buf_cap);
            }
            buf.clear();
            if guard.buf_pool.len() < guard.buf_pool.capacity() {
                guard.buf_pool.push(buf);
            }
            return Err(anyhow::Error::msg(err));
        }
    };
    let body = buf.freeze();

    let pre_gen = guard.publisher.generation();
    let ticket = match enqueue_frozen(
        guard,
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
            let is_disconnect = err
                .downcast_ref::<PublishError>()
                .is_some_and(|e| matches!(e, PublishError::Disconnected | PublishError::Io(_)));
            if is_disconnect {
                cancel_stale_pending_entries(guard, pre_gen);
                if let Err(rec_err) =
                    reconnect_once_for_gen(guard.publisher, reconnect_gate, pre_gen).await
                {
                    guard.stats.dropped_points =
                        guard.stats.dropped_points.saturating_add(points as u64);
                    guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
                    recycle_buffer(guard.buf_pool, body, guard.buf_cap);
                    if let Some(dom) = dom {
                        recycle_buffer(guard.buf_pool, dom, guard.buf_cap);
                    }
                    return Err(rec_err);
                }
                if !guard.pending.is_empty()
                    && let Err(re_err) = reenqueue_pending_fifo(
                        guard,
                        route,
                        stream,
                        lease_guard,
                        reconnect_gate,
                        duplicate_window,
                    )
                    .await
                {
                    guard.stats.dropped_points =
                        guard.stats.dropped_points.saturating_add(points as u64);
                    guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
                    recycle_buffer(guard.buf_pool, body, guard.buf_cap);
                    if let Some(dom) = dom {
                        recycle_buffer(guard.buf_pool, dom, guard.buf_cap);
                    }
                    return Err(re_err);
                }
                match enqueue_frozen(
                    guard,
                    subject,
                    stream_bytes,
                    msg_id_bytes,
                    &body,
                    lease_guard,
                )
                .await
                {
                    Ok(t) => t,
                    Err(retry_err) => {
                        guard.stats.dropped_points =
                            guard.stats.dropped_points.saturating_add(points as u64);
                        guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
                        recycle_buffer(guard.buf_pool, body, guard.buf_cap);
                        if let Some(dom) = dom {
                            recycle_buffer(guard.buf_pool, dom, guard.buf_cap);
                        }
                        return Err(retry_err);
                    }
                }
            } else {
                guard.stats.dropped_points =
                    guard.stats.dropped_points.saturating_add(points as u64);
                guard.stats.gap_events = guard.stats.gap_events.saturating_add(1);
                recycle_buffer(guard.buf_pool, body, guard.buf_cap);
                if let Some(dom) = dom {
                    recycle_buffer(guard.buf_pool, dom, guard.buf_cap);
                }
                return Err(err);
            }
        }
    };
    let now = Instant::now();
    guard.pending.push_back(PendingBatch {
        ticket: Some(ticket),
        confirmed: None,
        points,
        body,
        msg_id: id_buf,
        msg_id_len: msg_id_len as u8,
        enqueued_at: now,
        first_enqueued_at: now,
        attempts: 1,
    });
    if let Some(dom) = dom {
        let publish_res = match enqueue_frozen(
            guard,
            b"metrics.optical.dom",
            stream_bytes,
            &dom_id[..dom_id_len],
            &dom,
            lease_guard,
        )
        .await
        {
            Ok(ticket) => guard
                .publisher
                .wait_ack(ticket)
                .await
                .map(|_| ())
                .map_err(anyhow::Error::from),
            Err(err) => Err(err),
        };
        recycle_buffer(guard.buf_pool, dom, guard.buf_cap);
        publish_res?;
    }
    Ok(())
}

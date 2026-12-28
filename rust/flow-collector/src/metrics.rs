use anyhow::Result;
use log::{debug, info, warn};
use std::collections::HashMap;
use std::fmt::Write as _;
use std::io;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio::time::{interval, timeout};

pub struct ListenerMetrics {
    pub protocol: &'static str,
    pub listen_addr: String,
    pub packets_received: AtomicU64,
    pub flows_converted: AtomicU64,
    /// Total flows discarded *before* the publisher channel (currently only
    /// degenerate flows with 0 bytes and 0 packets).
    pub flows_dropped: AtomicU64,
    /// Flows rejected by `mpsc::try_send` because the per-listener publisher
    /// channel was at capacity. Tracked separately from `flows_dropped` so
    /// operators can tell parser-side filtering from backpressure overflow.
    pub channel_full_drops: AtomicU64,
    pub parse_errors: AtomicU64,
    /// Datagrams that could not be recognised as this protocol at all (wrong
    /// version, too short to scope). A UDP listener on a well-known port
    /// receives arbitrary internet noise -- a stray DNS reply, a port scan --
    /// so this is expected traffic, not a fault, and is counted apart from
    /// `parse_errors` so one stray packet cannot make a healthy listener look
    /// permanently broken.
    pub undecodable_datagrams: AtomicU64,
    /// Retired KV counter, kept zero for dashboard compatibility.
    pub template_store_restored: AtomicU64,
    /// Retired KV counter, kept zero for dashboard compatibility.
    pub template_store_codec_errors: AtomicU64,
    /// Retired KV counter, kept zero for dashboard compatibility.
    pub template_store_backend_errors: AtomicU64,
    /// Number of distinct exporters (sources) currently tracked by the
    /// AutoScopedParser for this listener. NetFlow only.
    pub source_count: AtomicU64,
    pub sampler_rate_rejections: AtomicU64,
    pub sampling_rate_clamped: AtomicU64,
    /// Options sampling rates newly stored or changed.
    pub options_sampling_rates_learned: AtomicU64,
    pub source_creator_evictions: AtomicU64,
    pub source_global_evictions: AtomicU64,
    pub tls_authenticated_sessions: AtomicU64,
    pub tls_auth_rejections: AtomicU64,
    pub tls_active_sessions: AtomicU64,
    pub tls_session_limit_rejections: AtomicU64,
    pub ipfix_frame_rejections: AtomicU64,
    pub udp_template_rejections: AtomicU64,
}

impl ListenerMetrics {
    pub fn new(protocol: &'static str, listen_addr: String) -> Self {
        Self {
            protocol,
            listen_addr,
            packets_received: AtomicU64::new(0),
            flows_converted: AtomicU64::new(0),
            flows_dropped: AtomicU64::new(0),
            channel_full_drops: AtomicU64::new(0),
            parse_errors: AtomicU64::new(0),
            undecodable_datagrams: AtomicU64::new(0),
            template_store_restored: AtomicU64::new(0),
            template_store_codec_errors: AtomicU64::new(0),
            template_store_backend_errors: AtomicU64::new(0),
            source_count: AtomicU64::new(0),
            sampler_rate_rejections: AtomicU64::new(0),
            sampling_rate_clamped: AtomicU64::new(0),
            options_sampling_rates_learned: AtomicU64::new(0),
            source_creator_evictions: AtomicU64::new(0),
            source_global_evictions: AtomicU64::new(0),
            tls_authenticated_sessions: AtomicU64::new(0),
            tls_auth_rejections: AtomicU64::new(0),
            tls_active_sessions: AtomicU64::new(0),
            tls_session_limit_rejections: AtomicU64::new(0),
            ipfix_frame_rejections: AtomicU64::new(0),
            udp_template_rejections: AtomicU64::new(0),
        }
    }
}

/// Per-subject drop counter. Records how many messages destined for a given
/// NATS subject were rejected because the per-listener publisher channel was
/// full. Operators consult this to identify which listener/subject combo is
/// overflowing.
///
/// This is intentionally a separate registry from `HostSliceMetricsRegistry`
/// because we want to track drops on *any* subject (the raw protocol subject
/// as well as host-slice fan-out subjects), not just the host-slice subset
/// that has a pre-allocated `HostSliceMetrics`.
#[derive(Default)]
pub struct SubjectDropRegistry {
    counters: RwLock<HashMap<String, Arc<AtomicU64>>>,
}

impl SubjectDropRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// Increment the drop counter for `subject`, creating it if it does not
    /// yet exist. Returns the new value.
    pub fn record_drop(&self, subject: &str) -> u64 {
        // Fast path: subject already known.
        if let Some(counter) = self
            .counters
            .read()
            .expect("subject drop lock poisoned")
            .get(subject)
        {
            return counter.fetch_add(1, Ordering::Relaxed) + 1;
        }

        // Slow path: insert a new counter under the write lock.
        let mut guard = self.counters.write().expect("subject drop lock poisoned");
        let counter = guard
            .entry(subject.to_string())
            .or_insert_with(|| Arc::new(AtomicU64::new(0)))
            .clone();
        drop(guard);
        counter.fetch_add(1, Ordering::Relaxed) + 1
    }

    /// Returns a sorted snapshot of `(subject, total_drops)` pairs.
    pub fn snapshot(&self) -> Vec<(String, u64)> {
        let guard = self.counters.read().expect("subject drop lock poisoned");
        let mut entries: Vec<(String, u64)> = guard
            .iter()
            .map(|(subject, counter)| (subject.clone(), counter.load(Ordering::Relaxed)))
            .collect();
        drop(guard);
        entries.sort_by(|left, right| left.0.cmp(&right.0));
        entries
    }
}

pub struct HostSliceMetrics {
    pub agent_id: String,
    pub subject: String,
    pub records_published: AtomicU64,
    pub bytes_published: AtomicU64,
    pub subscribers_active: AtomicU64,
}

impl HostSliceMetrics {
    pub fn new(agent_id: String, subject: String, subscribers_active: u64) -> Self {
        Self {
            agent_id,
            subject,
            records_published: AtomicU64::new(0),
            bytes_published: AtomicU64::new(0),
            subscribers_active: AtomicU64::new(subscribers_active),
        }
    }

    pub fn record_published_count(&self, count: usize, bytes: usize) {
        self.records_published
            .fetch_add(count as u64, Ordering::Relaxed);
        self.bytes_published
            .fetch_add(bytes as u64, Ordering::Relaxed);
    }
}

#[derive(Default)]
pub struct HostSliceMetricsRegistry {
    by_subject: HashMap<String, Arc<HostSliceMetrics>>,
}

impl HostSliceMetricsRegistry {
    pub fn new(slices: Vec<(String, String)>) -> Self {
        let by_subject = slices
            .into_iter()
            .map(|(agent_id, subject)| {
                (
                    subject.clone(),
                    Arc::new(HostSliceMetrics::new(agent_id, subject, 1)),
                )
            })
            .collect();

        Self { by_subject }
    }

    pub fn record_publish(&self, subject: &str, bytes: usize) {
        self.record_publish_count(subject, 1, bytes);
    }

    pub fn record_publish_count(&self, subject: &str, count: usize, bytes: usize) {
        if let Some(metrics) = self.by_subject.get(subject) {
            metrics.record_published_count(count, bytes);
        }
    }

    pub fn all(&self) -> Vec<Arc<HostSliceMetrics>> {
        let mut metrics: Vec<_> = self.by_subject.values().cloned().collect();
        metrics.sort_by(|left, right| left.subject.cmp(&right.subject));
        metrics
    }
}

pub struct MetricsReporter;

impl MetricsReporter {
    pub async fn run(
        listeners: Vec<Arc<ListenerMetrics>>,
        host_slices: Arc<HostSliceMetricsRegistry>,
        subject_drops: Arc<SubjectDropRegistry>,
    ) {
        let mut ticker = interval(Duration::from_secs(30));

        loop {
            ticker.tick().await;

            for metrics in &listeners {
                let packets = metrics.packets_received.load(Ordering::Relaxed);
                let flows = metrics.flows_converted.load(Ordering::Relaxed);
                let dropped = metrics.flows_dropped.load(Ordering::Relaxed);
                let channel_full = metrics.channel_full_drops.load(Ordering::Relaxed);
                let errors = metrics.parse_errors.load(Ordering::Relaxed);
                let undecodable = metrics.undecodable_datagrams.load(Ordering::Relaxed);
                let restored = metrics.template_store_restored.load(Ordering::Relaxed);
                let codec = metrics.template_store_codec_errors.load(Ordering::Relaxed);
                let backend = metrics
                    .template_store_backend_errors
                    .load(Ordering::Relaxed);
                let sources = metrics.source_count.load(Ordering::Relaxed);

                info!(
                    "[{}@{}] packets_received: {}, flows_converted: {}, flows_dropped: {}, \
                     channel_full_drops: {}, parse_errors: {}, undecodable_datagrams: {}, \
                     sources: {}, template_store_restored: {}, \
                     template_store_codec_errors: {}, template_store_backend_errors: {}",
                    metrics.protocol,
                    metrics.listen_addr,
                    packets,
                    flows,
                    dropped,
                    channel_full,
                    errors,
                    undecodable,
                    sources,
                    restored,
                    codec,
                    backend,
                );
            }

            for metrics in host_slices.all() {
                let records = metrics.records_published.load(Ordering::Relaxed);
                let bytes = metrics.bytes_published.load(Ordering::Relaxed);
                let subscribers = metrics.subscribers_active.load(Ordering::Relaxed);

                info!(
                    "[host-slice:{}@{}] records_published_total: {}, bytes_published_total: {}, subscribers_active: {}",
                    metrics.agent_id, metrics.subject, records, bytes, subscribers
                );
            }

            for (subject, drops) in subject_drops.snapshot() {
                if drops > 0 {
                    info!(
                        "[subject-drop:{}] channel_full_drops_total: {}",
                        subject, drops
                    );
                }
            }
        }
    }
}

/// Escape a Prometheus label value per the exposition format spec:
/// `\` -> `\\`, `"` -> `\"`, `\n` -> `\n`. Today our label values are
/// `host:port` strings that have none of these characters, but the
/// contract is "anything an operator puts in JSON ends up here" and we
/// don't want a future IPv6 zone identifier or unusual address format
/// to break the exposition.
fn escape_label(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '\\' => out.push_str(r"\\"),
            '"' => out.push_str(r#"\""#),
            '\n' => out.push_str(r"\n"),
            other => out.push(other),
        }
    }
    out
}

/// Emit one row per listener. `filter` lets a metric opt out of
/// listeners where it's structurally always zero (e.g. sFlow has no
/// templates, so template_store_* rows would be noise).
fn emit(
    out: &mut String,
    name: &str,
    ms: &[Arc<ListenerMetrics>],
    filter: impl Fn(&ListenerMetrics) -> bool,
    get: impl Fn(&ListenerMetrics) -> u64,
) {
    for m in ms {
        if !filter(m) {
            continue;
        }
        let _ = writeln!(
            out,
            "{}{{protocol=\"{}\",listen_addr=\"{}\"}} {}",
            name,
            escape_label(m.protocol),
            escape_label(&m.listen_addr),
            get(m),
        );
    }
}

fn render_admission_metrics(out: &mut String, listeners: &[Arc<ListenerMetrics>]) {
    type AdmissionValue = fn(&ListenerMetrics) -> u64;
    let admission_counters: [(&str, &str, AdmissionValue); 4] = [
        (
            "flow_collector_sampler_rate_rejections_total",
            "Sampler rate inserts rejected at capacity",
            |m: &ListenerMetrics| m.sampler_rate_rejections.load(Ordering::Relaxed),
        ),
        (
            "flow_collector_options_sampling_rates_learned_total",
            "Options sampling rates newly stored or changed",
            |m: &ListenerMetrics| m.options_sampling_rates_learned.load(Ordering::Relaxed),
        ),
        (
            "flow_collector_source_creator_evictions_total",
            "Parser evictions owned by the creating exporter IP",
            |m: &ListenerMetrics| m.source_creator_evictions.load(Ordering::Relaxed),
        ),
        (
            "flow_collector_source_global_evictions_total",
            "Global parser evictions for new exporter IPs",
            |m: &ListenerMetrics| m.source_global_evictions.load(Ordering::Relaxed),
        ),
    ];
    for (name, help, value) in admission_counters {
        let _ = writeln!(out, "# HELP {name} {help}\n# TYPE {name} counter");
        emit(
            out,
            name,
            listeners,
            |m| matches!(m.protocol, "netflow" | "ipfix_tls"),
            value,
        );
    }

    let security_counters: [(&str, AdmissionValue); 5] = [
        ("tls_authenticated_sessions", |m| {
            m.tls_authenticated_sessions.load(Ordering::Relaxed)
        }),
        ("tls_auth_rejections", |m| {
            m.tls_auth_rejections.load(Ordering::Relaxed)
        }),
        ("tls_session_limit_rejections", |m| {
            m.tls_session_limit_rejections.load(Ordering::Relaxed)
        }),
        ("ipfix_frame_rejections", |m| {
            m.ipfix_frame_rejections.load(Ordering::Relaxed)
        }),
        ("udp_template_rejections", |m| {
            m.udp_template_rejections.load(Ordering::Relaxed)
        }),
    ];
    for (name, value) in security_counters {
        let full = format!("flow_collector_{name}_total");
        let _ = writeln!(
            out,
            "# HELP {full} Collector security admission events\n# TYPE {full} counter"
        );
        emit(out, &full, listeners, |_| true, value);
    }
    let _ = writeln!(
        out,
        "# HELP flow_collector_sampling_rate_clamped_total Exporter-declared sampling rates clamped to max_sampling_rate\n# TYPE flow_collector_sampling_rate_clamped_total counter"
    );
    // Every protocol clamps: sFlow included, and a netflow listener routes
    // sFlow datagrams through its own fallback.
    emit(
        out,
        "flow_collector_sampling_rate_clamped_total",
        listeners,
        |_| true,
        |m: &ListenerMetrics| m.sampling_rate_clamped.load(Ordering::Relaxed),
    );
    let _ = writeln!(
        out,
        "# HELP flow_collector_tls_active_sessions Authenticated active sessions\n# TYPE flow_collector_tls_active_sessions gauge"
    );
    emit(
        out,
        "flow_collector_tls_active_sessions",
        listeners,
        |m| m.protocol == "ipfix_tls",
        |m| m.tls_active_sessions.load(Ordering::Relaxed),
    );

    // Retired KV metrics remain zero for dashboard compatibility.
    let (rejected, failed, bytes) = (0, 0, 0);
    for (name, help, kind, value) in [
        (
            "flow_collector_template_store_budget_rejections_total",
            "Store calls rejected before enqueue by operation or value-size budgets",
            "counter",
            rejected,
        ),
        (
            "flow_collector_template_store_mutation_failures_total",
            "Failed or expired NATS KV mutations",
            "counter",
            failed,
        ),
        (
            "flow_collector_template_store_bucket_bytes",
            "Bytes in the shared NATS KV template bucket",
            "gauge",
            bytes,
        ),
    ] {
        let _ = writeln!(out, "# HELP {name} {help}\n# TYPE {name} {kind}");
        let _ = writeln!(out, "{name} {value}");
    }
}

/// Render the current ListenerMetrics snapshot in Prometheus text exposition
/// format (https://prometheus.io/docs/instrumenting/exposition_formats/).
///
/// Hand-rolled rather than pulling in the `prometheus` crate because we
/// have a small fixed set of metrics and no need for histograms / summaries.
pub fn render_prometheus(listeners: &[Arc<ListenerMetrics>]) -> String {
    let mut out = String::with_capacity(1024);

    macro_rules! help_type {
        ($name:expr, $help:expr, $type:expr) => {{
            let _ = writeln!(out, "# HELP {} {}", $name, $help);
            let _ = writeln!(out, "# TYPE {} {}", $name, $type);
        }};
    }

    let any = |_: &ListenerMetrics| true;
    let netflow_only = |m: &ListenerMetrics| matches!(m.protocol, "netflow" | "ipfix_tls");

    render_admission_metrics(&mut out, listeners);

    help_type!(
        "flow_collector_packets_received_total",
        "Total UDP datagrams received by the listener",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_packets_received_total",
        listeners,
        any,
        |m| m.packets_received.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_flows_converted_total",
        "Total flow records successfully decoded and forwarded to NATS",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_flows_converted_total",
        listeners,
        any,
        |m| m.flows_converted.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_flows_dropped_total",
        "Total flow records dropped (degenerate, channel full, etc.)",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_flows_dropped_total",
        listeners,
        any,
        |m| m.flows_dropped.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_parse_errors_total",
        "Total UDP datagrams that failed to parse",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_parse_errors_total",
        listeners,
        any,
        |m| m.parse_errors.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_sources",
        "Distinct exporter sources currently tracked by the parser",
        "gauge"
    );
    emit(
        &mut out,
        "flow_collector_sources",
        listeners,
        netflow_only,
        |m| m.source_count.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_template_store_restored_total",
        "Templates restored from the secondary store on cache miss",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_template_store_restored_total",
        listeners,
        netflow_only,
        |m| m.template_store_restored.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_template_store_codec_errors_total",
        "Corrupted secondary-store payloads (wire-format mismatch or garbage)",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_template_store_codec_errors_total",
        listeners,
        netflow_only,
        |m| m.template_store_codec_errors.load(Ordering::Relaxed),
    );

    help_type!(
        "flow_collector_template_store_backend_errors_total",
        "Backend (NATS KV) get/put/remove failures",
        "counter"
    );
    emit(
        &mut out,
        "flow_collector_template_store_backend_errors_total",
        listeners,
        netflow_only,
        |m| m.template_store_backend_errors.load(Ordering::Relaxed),
    );

    out
}

/// Maximum simultaneous in-flight general `/metrics` connections. Prometheus
/// scrape rates rarely exceed 1 conn/sec; the cap is a defensive ceiling
/// against a misbehaving or hostile scraper holding many connections
/// open. Excess connections are rejected immediately so the FD is freed,
/// rather than queued (which would let an attacker exhaust file
/// descriptors by just opening sockets).
const MAX_CONCURRENT_CONNECTIONS: usize = 64;

/// Reserved connection permits dedicated to readiness probes (`/readyz`).
/// Ensures probe requests can be served even if all general connections
/// are saturated by slow or misbehaving scrapers.
const RESERVED_PROBE_PERMITS: usize = 4;

/// Maximum simultaneous connections from a single non-loopback peer IP.
/// Prevents a single host from exhausting the concurrency pool.
const MAX_CONCURRENT_CONNECTIONS_PER_PEER: usize = 8;

/// Maximum number of header lines permitted in a request.
const MAX_HEADER_COUNT: usize = 32;

/// Total deadline for reading the request line and all header lines.
/// Bounds slowloris attacks that dribble bytes within the per-line `READ_TIMEOUT`.
const TOTAL_REQUEST_TIMEOUT: Duration = Duration::from_secs(5);

/// Maximum bytes read from a single `/metrics` request (request line +
/// headers). A correctly formed Prometheus scrape is under 1 KiB; 8 KiB
/// leaves room for verbose `User-Agent` headers without enabling abuse.
/// Anything larger is treated as malformed and the connection is dropped
/// without a response.
const MAX_REQUEST_BYTES: u64 = 8 * 1024;

/// Per-read deadline for the request line and each header line. A
/// well-behaved scraper writes the entire request in one TCP segment;
/// 3 seconds is generous for any realistic network path while bounding
/// the cost of slowloris-style dribbling.
const READ_TIMEOUT: Duration = Duration::from_secs(3);

/// Deadline for writing the response. The exposition is small (typically
/// a few KiB) so 5 seconds is plenty even on a slow link; bounded so a
/// client with a closed receive window cannot pin a server task forever.
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Clone)]
struct PeerTracker {
    counts: Arc<Mutex<HashMap<IpAddr, usize>>>,
    max_per_peer: usize,
}

struct PeerPermit {
    counts: Arc<Mutex<HashMap<IpAddr, usize>>>,
    ip: IpAddr,
}

impl Drop for PeerPermit {
    fn drop(&mut self) {
        if self.ip.is_loopback() {
            return;
        }
        let mut map = self.counts.lock().expect("peer tracker lock poisoned");
        if let Some(entry) = map.get_mut(&self.ip) {
            if *entry <= 1 {
                map.remove(&self.ip);
            } else {
                *entry -= 1;
            }
        }
    }
}

impl PeerTracker {
    fn new(max_per_peer: usize) -> Self {
        Self {
            counts: Arc::new(Mutex::new(HashMap::new())),
            max_per_peer,
        }
    }

    fn try_acquire(&self, ip: IpAddr) -> Option<PeerPermit> {
        if ip.is_loopback() {
            return Some(PeerPermit {
                counts: Arc::clone(&self.counts),
                ip,
            });
        }
        let mut map = self.counts.lock().expect("peer tracker lock poisoned");
        let count = map.entry(ip).or_insert(0);
        if *count >= self.max_per_peer {
            None
        } else {
            *count += 1;
            Some(PeerPermit {
                counts: Arc::clone(&self.counts),
                ip,
            })
        }
    }
}

/// Spawn a tiny HTTP server on `addr` that serves the Prometheus
/// exposition at `GET /metrics` and publisher readiness at `GET /readyz`.
/// Any other path returns 404. Hand-rolled HTTP/1.1 to avoid pulling
/// axum/hyper in for two endpoints.
///
/// `/readyz` is deliberately NOT the same signal as "this server is
/// answering": it reports `200` with body `ready` only while `ready_path`
/// exists on disk (the same file `Publisher::mark_publisher_ready` /
/// `clear_publisher_ready` write). Otherwise it reports `503` with
/// `not ready: {reason}`, read from the sibling file
/// [`not_ready_reason_path`]. A missing reason file uses
/// [`NOT_READY_REASON_FALLBACK`]. The HTTP server itself binds independently
/// of the publisher (see `main.rs`), so `/metrics` alone would report a pod
/// Ready before it has ever connected to NATS -- this is what the Helm
/// readinessProbe checks instead.
///
/// Defensive measures:
/// * Per-connection read/write timeouts (see [`READ_TIMEOUT`],
///   [`WRITE_TIMEOUT`]) and overall request timeout ([`TOTAL_REQUEST_TIMEOUT`]).
/// * Bounded total request size (see [`MAX_REQUEST_BYTES`]) so a
///   slowloris client can't keep a connection alive by trickling
///   bytes within the per-read timeout.
/// * Bounded header count (see [`MAX_HEADER_COUNT`]).
/// * Bounded concurrent connections (see [`MAX_CONCURRENT_CONNECTIONS`])
///   with reserved probe permits (see [`RESERVED_PROBE_PERMITS`]).
/// * Per-peer connection limit (see [`MAX_CONCURRENT_CONNECTIONS_PER_PEER`]).
pub async fn run_prometheus_server(
    addr: String,
    listeners: Vec<Arc<ListenerMetrics>>,
    ready_path: PathBuf,
) -> Result<()> {
    let socket = TcpListener::bind(&addr)
        .await
        .map_err(|e| anyhow::anyhow!("bind metrics server on {}: {}", addr, e))?;
    info!(
        "Prometheus metrics endpoint listening on http://{}/metrics (max_concurrent={}, reserved_probe={}, max_per_peer={})",
        addr,
        MAX_CONCURRENT_CONNECTIONS,
        RESERVED_PROBE_PERMITS,
        MAX_CONCURRENT_CONNECTIONS_PER_PEER
    );

    let general_limiter = Arc::new(Semaphore::new(MAX_CONCURRENT_CONNECTIONS));
    let probe_limiter = Arc::new(Semaphore::new(RESERVED_PROBE_PERMITS));
    let peer_tracker = PeerTracker::new(MAX_CONCURRENT_CONNECTIONS_PER_PEER);

    loop {
        let (conn, peer) = match socket.accept().await {
            Ok(v) => v,
            Err(e) => {
                warn!("metrics accept error: {}", e);
                continue;
            }
        };

        // Enforce per-peer connection cap for non-loopback clients.
        let peer_permit = match peer_tracker.try_acquire(peer.ip()) {
            Some(p) => p,
            None => {
                debug!(
                    "metrics peer {} reached concurrency limit ({}); dropping conn",
                    peer.ip(),
                    MAX_CONCURRENT_CONNECTIONS_PER_PEER
                );
                drop(conn);
                continue;
            }
        };

        // Fast-fail when we're at capacity — drop the connection so the FD
        // is released immediately. Queueing would let an attacker exhaust
        // ulimit by opening N+1 sockets and walking away.
        // Try general capacity first, falling back to reserved probe capacity.
        let (permit, is_probe) = match Arc::clone(&general_limiter).try_acquire_owned() {
            Ok(p) => (p, false),
            Err(_) => match Arc::clone(&probe_limiter).try_acquire_owned() {
                Ok(p) => (p, true),
                Err(_) => {
                    debug!(
                        "metrics server at concurrency limit ({}+{}); dropping conn from {}",
                        MAX_CONCURRENT_CONNECTIONS, RESERVED_PROBE_PERMITS, peer
                    );
                    drop(conn);
                    continue;
                }
            },
        };

        let listeners = listeners.clone();
        let ready_path = ready_path.clone();
        tokio::spawn(async move {
            // Permits are held for the lifetime of this task and released on
            // drop, regardless of how serve_one exits.
            let _permit: OwnedSemaphorePermit = permit;
            let _peer_permit: PeerPermit = peer_permit;
            if let Err(e) = serve_one(conn, &listeners, &ready_path, is_probe).await {
                warn!("metrics conn from {} error: {}", peer, e);
            }
        });
    }
}

/// Fallback body text when the publisher has not written a reason yet.
pub(crate) const NOT_READY_REASON_FALLBACK: &str = "publisher has not reported ready";

const NOT_READY_REASON_MAX_CHARS: usize = 300;
const NOT_READY_REASON_READ_MAX: usize = 512;

/// Sibling of the ready marker. `with_extension` would turn
/// `flow-collector.ready` into `flow-collector.reason`, so the suffix is
/// appended to the file name instead.
pub(crate) fn not_ready_reason_path(ready_path: &Path) -> PathBuf {
    let mut name = ready_path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "flow-collector.ready".to_string());
    name.push_str(".reason");
    match ready_path.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent.join(name),
        _ => PathBuf::from(name),
    }
}

/// Collapse whitespace, drop CR/LF, and cap the probe body at a char boundary.
pub(crate) fn sanitize_not_ready_reason(raw: &str) -> String {
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    let trimmed = collapsed.trim();
    if trimmed.is_empty() {
        return NOT_READY_REASON_FALLBACK.to_string();
    }
    trimmed.chars().take(NOT_READY_REASON_MAX_CHARS).collect()
}

fn read_not_ready_reason(ready_path: &Path) -> String {
    let path = not_ready_reason_path(ready_path);
    let mut file = match std::fs::File::open(&path) {
        Ok(file) => file,
        Err(_) => return NOT_READY_REASON_FALLBACK.to_string(),
    };
    let mut buf = [0u8; NOT_READY_REASON_READ_MAX];
    let n = match std::io::Read::read(&mut file, &mut buf) {
        Ok(n) => n,
        Err(_) => return NOT_READY_REASON_FALLBACK.to_string(),
    };
    sanitize_not_ready_reason(&String::from_utf8_lossy(&buf[..n]))
}

async fn serve_one(
    conn: tokio::net::TcpStream,
    listeners: &[Arc<ListenerMetrics>],
    ready_path: &Path,
    is_probe_permit: bool,
) -> io::Result<()> {
    let (read_half, mut write_half) = conn.into_split();
    // `take` caps how many bytes the BufReader can pull from the socket.
    // After MAX_REQUEST_BYTES the reader returns EOF, which the read_line
    // calls below treat as "client disconnected" and bail without
    // responding. This bounds slowloris-style attacks even within the
    // per-read timeout window.
    let bounded = read_half.take(MAX_REQUEST_BYTES);
    let mut reader = BufReader::new(bounded);

    // Read the request line and headers bounded by both per-read timeout and TOTAL_REQUEST_TIMEOUT.
    let read_result = timeout(TOTAL_REQUEST_TIMEOUT, async {
        let mut request_line = String::new();
        let n = match timeout(READ_TIMEOUT, reader.read_line(&mut request_line)).await {
            Ok(r) => r?,
            Err(_) => {
                debug!("metrics request-line read timed out");
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "request-line timeout",
                ));
            }
        };
        if n == 0 {
            // EOF before request line — client disconnected or hit MAX_REQUEST_BYTES.
            return Ok(None);
        }

        // Drain headers (until empty line) so we don't leave the socket in a
        // weird half-read state. Enforce MAX_HEADER_COUNT.
        let mut header_count = 0;
        loop {
            header_count += 1;
            if header_count > MAX_HEADER_COUNT {
                debug!(
                    "metrics request exceeded max header count ({})",
                    MAX_HEADER_COUNT
                );
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "too many header lines",
                ));
            }

            let mut header = String::new();
            let m = match timeout(READ_TIMEOUT, reader.read_line(&mut header)).await {
                Ok(r) => r?,
                Err(_) => {
                    debug!("metrics header read timed out");
                    return Err(io::Error::new(io::ErrorKind::TimedOut, "header timeout"));
                }
            };
            if m == 0 || header == "\r\n" || header == "\n" {
                break;
            }
        }
        Ok(Some(request_line))
    })
    .await;

    let request_line = match read_result {
        Ok(Ok(Some(line))) => line,
        Ok(Ok(None)) => return Ok(()),
        Ok(Err(_)) => return Ok(()),
        Err(_) => {
            debug!("metrics total request read timed out");
            return Ok(());
        }
    };

    let path = request_line.split_whitespace().nth(1).unwrap_or("/");

    // A connection admitted under a reserved probe permit may only request /readyz.
    // Drop non-probe requests immediately to preserve probe slots.
    if is_probe_permit && !path.starts_with("/readyz") {
        debug!(
            "metrics server dropping non-readyz path {:?} on probe permit",
            path
        );
        return Ok(());
    }

    let (status, body) = if path.starts_with("/readyz") {
        // Same file Publisher::mark_publisher_ready/clear_publisher_ready
        // write on the connect/disconnect path -- this is what makes the
        // probe reflect true publisher readiness rather than just "the
        // metrics HTTP server has bound its socket".
        if ready_path.exists() {
            ("200 OK", "ready\n".to_string())
        } else {
            let reason = read_not_ready_reason(ready_path);
            ("503 Service Unavailable", format!("not ready: {reason}\n"))
        }
    } else if path.starts_with("/metrics") {
        ("200 OK", render_prometheus(listeners))
    } else {
        debug!("metrics server returning 404 for path {:?}", path);
        ("404 Not Found", "not found\n".to_string())
    };

    let resp = format!(
        "HTTP/1.1 {}\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        status,
        body.len(),
        body,
    );

    // Write timeout protects against a client with a closed receive
    // window that would otherwise keep the task pinned indefinitely.
    match timeout(WRITE_TIMEOUT, async {
        write_half.write_all(resp.as_bytes()).await?;
        write_half.shutdown().await?;
        io::Result::Ok(())
    })
    .await
    {
        Ok(r) => r?,
        Err(_) => {
            debug!("metrics response write timed out");
            return Ok(());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn host_slice_registry_records_published_bytes_by_subject() {
        let registry = HostSliceMetricsRegistry::new(vec![(
            "agent-1".to_string(),
            "flow.host-slice.agent-1".to_string(),
        )]);

        registry.record_publish("flow.host-slice.agent-1", 128);
        registry.record_publish("flows.raw.netflow", 1024);

        let metrics = registry.all();

        assert_eq!(metrics.len(), 1);
        assert_eq!(metrics[0].agent_id, "agent-1");
        assert_eq!(metrics[0].records_published.load(Ordering::Relaxed), 1);
        assert_eq!(metrics[0].bytes_published.load(Ordering::Relaxed), 128);
        assert_eq!(metrics[0].subscribers_active.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn subject_drop_registry_accumulates_per_subject() {
        let registry = SubjectDropRegistry::new();

        assert_eq!(registry.record_drop("flows.raw.sflow"), 1);
        assert_eq!(registry.record_drop("flows.raw.sflow"), 2);
        assert_eq!(registry.record_drop("flow.host-slice.agent-1"), 1);

        let snapshot = registry.snapshot();
        assert_eq!(
            snapshot,
            vec![
                ("flow.host-slice.agent-1".to_string(), 1),
                ("flows.raw.sflow".to_string(), 2),
            ]
        );
    }

    #[test]
    fn subject_drop_registry_snapshot_empty_when_no_drops() {
        let registry = SubjectDropRegistry::new();
        assert!(registry.snapshot().is_empty());
    }

    use super::*;
    use tokio::io::AsyncReadExt;
    use tokio::net::TcpStream;

    #[test]
    fn escape_label_handles_quotes_backslashes_newlines() {
        assert_eq!(escape_label("simple"), "simple");
        assert_eq!(escape_label(r#"with"quote"#), r#"with\"quote"#);
        assert_eq!(escape_label(r"with\back"), r"with\\back");
        assert_eq!(escape_label("with\nnewline"), r"with\nnewline");
        assert_eq!(escape_label("0.0.0.0:2055"), "0.0.0.0:2055");
    }

    #[test]
    fn template_store_metrics_only_emit_for_netflow_listeners() {
        let nf = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        let sf = Arc::new(ListenerMetrics::new("sflow", "0.0.0.0:6343".into()));
        let out = render_prometheus(&[nf, sf]);
        // Both should appear for packets_received
        assert!(out.contains(r#"flow_collector_packets_received_total{protocol="netflow""#));
        assert!(out.contains(r#"flow_collector_packets_received_total{protocol="sflow""#));
        // sFlow should NOT appear in template_store_* rows
        assert!(out.contains(r#"flow_collector_template_store_restored_total{protocol="netflow""#));
        assert!(!out.contains(r#"flow_collector_template_store_restored_total{protocol="sflow""#));
        assert!(!out.contains(r#"flow_collector_sources{protocol="sflow""#));
    }

    /// Spawn the server bound to a random port and return the address +
    /// the JoinHandle so callers can abort if needed.
    async fn spawn_test_server(listeners: Vec<Arc<ListenerMetrics>>) -> std::net::SocketAddr {
        let socket = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        drop(socket);
        let addr_str = addr.to_string();
        // These tests never touch /readyz; a path that never exists is fine.
        let ready_path = std::env::temp_dir().join("flow-collector-metrics-test-unused-ready");
        tokio::spawn(async move {
            let _ = run_prometheus_server(addr_str, listeners, ready_path).await;
        });
        // Tiny delay for the server's bind to land before tests connect.
        tokio::time::sleep(Duration::from_millis(50)).await;
        addr
    }

    /// Slow-client / slowloris defense: connect, never write a complete
    /// request line, verify the server closes the connection within the
    /// read timeout window instead of hanging forever.
    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_drops_idle_connection_within_read_timeout() {
        let nf = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        let addr = spawn_test_server(vec![nf]).await;

        // Connect, send nothing, then read until EOF. The server should
        // close us out around READ_TIMEOUT (3s); we give it 2x as a buffer
        // and assert close happens *before* the buffer expires.
        let mut s = TcpStream::connect(addr).await.unwrap();
        let close = tokio::time::timeout(READ_TIMEOUT * 2, async move {
            let mut buf = Vec::new();
            // read_to_end returns when the peer closes the write half.
            s.read_to_end(&mut buf).await.unwrap();
            buf
        })
        .await;
        assert!(
            close.is_ok(),
            "server should close idle connection within 2x READ_TIMEOUT, but did not"
        );
    }

    /// Concurrency cap: open more than MAX_CONCURRENT_CONNECTIONS slow
    /// connections, then verify a fresh `/metrics` request still gets
    /// served (i.e. the cap fast-fails new conns rather than queueing
    /// them — meaning the accept loop keeps running and a real scraper
    /// isn't starved by a slowloris flood).
    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_concurrency_cap_fast_fails_excess_connections() {
        let nf = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        let addr = spawn_test_server(vec![nf]).await;

        // Hold MAX_CONCURRENT_CONNECTIONS slow connections open. We don't
        // need to write anything — leaving them idle keeps the permits
        // taken until the server times them out.
        let mut hogs = Vec::with_capacity(MAX_CONCURRENT_CONNECTIONS);
        for _ in 0..MAX_CONCURRENT_CONNECTIONS {
            hogs.push(TcpStream::connect(addr).await.unwrap());
        }
        // Brief settle so the server's accept loop has run for each.
        tokio::time::sleep(Duration::from_millis(50)).await;

        // Excess connection. The accept happens (TCP-level), then the
        // server fast-fails: it drops the conn, peer sees connection
        // closed before any response. Either way, we should NOT hang.
        let mut excess = TcpStream::connect(addr).await.unwrap();
        let _ = excess
            .write_all(b"GET /metrics HTTP/1.1\r\nHost: x\r\n\r\n")
            .await;
        let mut resp = Vec::new();
        let read =
            tokio::time::timeout(Duration::from_secs(2), excess.read_to_end(&mut resp)).await;
        assert!(
            read.is_ok(),
            "excess connection should not hang past 2s — server should drop it fast"
        );
        // Either: we got dropped immediately (resp empty), or the server
        // happened to have a free permit by the time it processed us.
        // Both are acceptable; the failure mode is "task hangs forever".
        // Drop the hogs so the test cleans up promptly.
        drop(hogs);
    }

    /// End-to-end smoke test of `run_prometheus_server`: spin it up on a
    /// random port, hit `/metrics` and a 404 path, verify response shape.
    /// Catches partial-read regressions in the request reader.
    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_serves_metrics_and_404() {
        let nf = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        nf.packets_received.store(123, Ordering::Relaxed);
        let listeners = vec![nf];

        // Bind ephemerally so tests run in parallel safely.
        let socket = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        // Re-bind via run_prometheus_server for a fair test of its accept loop.
        drop(socket);
        let listeners_for_server = listeners.clone();
        let addr_str = addr.to_string();
        // This test only exercises /metrics and 404; /readyz has its own
        // dedicated test below.
        let ready_path = std::env::temp_dir().join("flow-collector-metrics-test-unused-ready");
        tokio::spawn(async move {
            let _ = run_prometheus_server(addr_str, listeners_for_server, ready_path).await;
        });
        // Tiny delay for the server to start listening.
        tokio::time::sleep(Duration::from_millis(50)).await;

        // Happy path: GET /metrics
        let mut s = TcpStream::connect(addr).await.unwrap();
        s.write_all(b"GET /metrics HTTP/1.1\r\nHost: x\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        s.read_to_string(&mut resp).await.unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 OK"), "resp={resp}");
        assert!(resp.contains("flow_collector_packets_received_total"));
        assert!(resp.contains(" 123"));

        // 404 path
        let mut s = TcpStream::connect(addr).await.unwrap();
        s.write_all(b"GET /nope HTTP/1.1\r\nHost: x\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        s.read_to_string(&mut resp).await.unwrap();
        assert!(resp.starts_with("HTTP/1.1 404 Not Found"), "resp={resp}");

        // Partial-read regression: write the request line in two chunks
        // with a brief pause. With the old single-1KB-read code this would
        // mis-parse and 404 intermittently; with BufReader::read_line it
        // should still serve /metrics.
        let mut s = TcpStream::connect(addr).await.unwrap();
        s.write_all(b"GET /metr").await.unwrap();
        s.flush().await.unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        s.write_all(b"ics HTTP/1.1\r\nHost: x\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        s.read_to_string(&mut resp).await.unwrap();
        assert!(
            resp.starts_with("HTTP/1.1 200 OK"),
            "split-read resp={resp}"
        );
        assert!(resp.contains("flow_collector_packets_received_total"));
    }

    /// `/readyz` must track the *marker file*, not just "the metrics server
    /// has bound its socket" -- that distinction is the whole point of the
    /// endpoint (see `run_prometheus_server` docs): a pod that has bound
    /// its metrics port but not yet connected to NATS must read 503, and
    /// only flip to 200 once `Publisher::mark_publisher_ready`'s marker
    /// file actually exists.
    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_readyz_tracks_marker_file_not_socket_bind() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let ready_path = std::env::temp_dir().join(format!("flow-collector-readyz-test-{nanos}"));
        let reason_path = not_ready_reason_path(&ready_path);
        // Guarantee a clean slate even if a previous run of this test
        // process crashed before cleanup.
        let _ = std::fs::remove_file(&ready_path);
        let _ = std::fs::remove_file(&reason_path);

        let listeners: Vec<Arc<ListenerMetrics>> = vec![];
        let socket = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        drop(socket);
        let addr_str = addr.to_string();
        let ready_path_for_server = ready_path.clone();
        tokio::spawn(async move {
            let _ = run_prometheus_server(addr_str, listeners, ready_path_for_server).await;
        });
        tokio::time::sleep(Duration::from_millis(50)).await;

        async fn get_readyz(addr: std::net::SocketAddr) -> String {
            let mut s = TcpStream::connect(addr).await.unwrap();
            s.write_all(b"GET /readyz HTTP/1.1\r\nHost: x\r\n\r\n")
                .await
                .unwrap();
            let mut resp = String::new();
            s.read_to_string(&mut resp).await.unwrap();
            resp
        }

        // Marker absent and no reason file: the probe names the fallback.
        let resp = get_readyz(addr).await;
        assert!(
            resp.starts_with("HTTP/1.1 503 Service Unavailable"),
            "resp={resp}"
        );
        assert!(
            resp.contains("not ready: publisher has not reported ready\n"),
            "resp={resp}"
        );

        // A sibling reason file is the body. Whitespace and a long line are
        // collapsed and capped so a probe body stays one line.
        let messy = format!(
            "subjects\toverlap\r\nwith an existing stream {}",
            "x".repeat(400)
        );
        std::fs::write(&reason_path, messy.as_bytes()).unwrap();
        let resp = get_readyz(addr).await;
        assert!(
            resp.starts_with("HTTP/1.1 503 Service Unavailable"),
            "resp={resp}"
        );
        let expected_reason = format!(
            "subjects overlap with an existing stream {}",
            "x".repeat(300 - "subjects overlap with an existing stream ".len())
        );
        assert!(
            resp.contains(&format!("not ready: {expected_reason}\n")),
            "resp={resp}"
        );
        assert!(
            !resp.contains(&"x".repeat(301)),
            "reason was not capped: resp={resp}"
        );

        // Marker created (mirrors Publisher::mark_publisher_ready): ready,
        // even while the reason file is still present.
        std::fs::write(&ready_path, b"ready\n").unwrap();
        let resp = get_readyz(addr).await;
        assert!(resp.starts_with("HTTP/1.1 200 OK"), "resp={resp}");
        assert!(resp.contains("\r\n\r\nready\n"), "resp={resp}");
        assert!(!resp.contains("not ready:"), "resp={resp}");

        // Marker removed (mirrors Publisher::clear_publisher_ready): not
        // ready again -- the socket never stopped listening, proving this
        // is not just "the server is up". The reason file is served again.
        std::fs::remove_file(&ready_path).unwrap();
        let resp = get_readyz(addr).await;
        assert!(
            resp.starts_with("HTTP/1.1 503 Service Unavailable"),
            "resp={resp}"
        );
        assert!(
            resp.contains(&format!("not ready: {expected_reason}\n")),
            "resp={resp}"
        );
        let _ = std::fs::remove_file(&reason_path);
    }

    #[test]
    fn render_includes_all_listeners_and_metric_names() {
        let a = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        let b = Arc::new(ListenerMetrics::new("sflow", "0.0.0.0:6343".into()));
        a.packets_received.store(42, Ordering::Relaxed);
        a.template_store_restored.store(7, Ordering::Relaxed);
        b.flows_converted.store(99, Ordering::Relaxed);

        let out = render_prometheus(&[a, b]);

        // Every metric name appears with HELP/TYPE
        for name in [
            "flow_collector_packets_received_total",
            "flow_collector_flows_converted_total",
            "flow_collector_flows_dropped_total",
            "flow_collector_parse_errors_total",
            "flow_collector_sources",
            "flow_collector_template_store_restored_total",
            "flow_collector_template_store_codec_errors_total",
            "flow_collector_template_store_backend_errors_total",
        ] {
            assert!(
                out.contains(&format!("# HELP {}", name)),
                "missing HELP for {name}\n{out}"
            );
            assert!(
                out.contains(&format!("# TYPE {}", name)),
                "missing TYPE for {name}\n{out}"
            );
        }

        // Both listeners are emitted with their labels
        assert!(out.contains(r#"protocol="netflow""#));
        assert!(out.contains(r#"protocol="sflow""#));
        assert!(out.contains(r#"listen_addr="0.0.0.0:2055""#));
        assert!(out.contains(r#"listen_addr="0.0.0.0:6343""#));

        // Counter values land on the right line
        assert!(
            out.contains(
                r#"flow_collector_packets_received_total{protocol="netflow",listen_addr="0.0.0.0:2055"} 42"#
            )
        );
        assert!(
            out.contains(
                r#"flow_collector_template_store_restored_total{protocol="netflow",listen_addr="0.0.0.0:2055"} 7"#
            )
        );
        assert!(
            out.contains(
                r#"flow_collector_flows_converted_total{protocol="sflow",listen_addr="0.0.0.0:6343"} 99"#
            )
        );
    }

    #[test]
    fn peer_tracker_limits_concurrent_connections_per_non_loopback_ip() {
        let tracker = PeerTracker::new(8);
        let external_ip: IpAddr = "192.0.2.1".parse().unwrap();

        let mut permits = Vec::new();
        for _ in 0..8 {
            let permit = tracker.try_acquire(external_ip);
            assert!(permit.is_some(), "should acquire up to 8 permits");
            permits.push(permit.unwrap());
        }

        // 9th permit should fail
        assert!(
            tracker.try_acquire(external_ip).is_none(),
            "9th permit should be rejected"
        );

        // Drop one permit, acquire should succeed
        drop(permits.pop());
        let extra = tracker.try_acquire(external_ip);
        assert!(
            extra.is_some(),
            "permit acquisition should succeed after drop"
        );

        // Loopback should never be capped
        let loopback_ip: IpAddr = "127.0.0.1".parse().unwrap();
        let mut loopback_permits = Vec::new();
        for _ in 0..20 {
            let permit = tracker.try_acquire(loopback_ip);
            assert!(
                permit.is_some(),
                "loopback should be exempt from per-peer cap"
            );
            loopback_permits.push(permit.unwrap());
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_serves_readyz_when_general_connections_saturated() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let ready_path = std::env::temp_dir().join(format!("flow-collector-readyz-sat-{nanos}"));
        std::fs::write(&ready_path, b"ready\n").unwrap();

        let listeners: Vec<Arc<ListenerMetrics>> = vec![];
        let socket = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        drop(socket);
        let addr_str = addr.to_string();
        let ready_path_for_server = ready_path.clone();
        tokio::spawn(async move {
            let _ = run_prometheus_server(addr_str, listeners, ready_path_for_server).await;
        });
        tokio::time::sleep(Duration::from_millis(50)).await;

        // Saturate all 64 general connection permits with idle sockets
        let mut hogs = Vec::with_capacity(MAX_CONCURRENT_CONNECTIONS);
        for _ in 0..MAX_CONCURRENT_CONNECTIONS {
            hogs.push(TcpStream::connect(addr).await.unwrap());
        }
        tokio::time::sleep(Duration::from_millis(50)).await;

        // 65th connection requests /readyz; served via reserved probe permits
        let mut probe = TcpStream::connect(addr).await.unwrap();
        probe
            .write_all(b"GET /readyz HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        let read =
            tokio::time::timeout(Duration::from_secs(2), probe.read_to_string(&mut resp)).await;
        assert!(
            read.is_ok(),
            "readyz probe should answer even when general pool is saturated"
        );
        assert!(resp.starts_with("HTTP/1.1 200 OK"), "resp={resp}");
        assert!(resp.contains("ready\n"), "resp={resp}");

        drop(hogs);
        let _ = std::fs::remove_file(&ready_path);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_drops_connection_exceeding_max_headers() {
        let nf = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        let addr = spawn_test_server(vec![nf]).await;

        let mut s = TcpStream::connect(addr).await.unwrap();
        // Send request line followed by 35 headers (MAX_HEADER_COUNT is 32)
        s.write_all(b"GET /metrics HTTP/1.1\r\n").await.unwrap();
        for i in 0..35 {
            let h = format!("X-Custom-Header-{}: test\r\n", i);
            // The server may enforce the limit before all remaining headers
            // reach its socket. An early close is the behavior under test.
            if let Err(error) = s.write_all(h.as_bytes()).await {
                assert!(matches!(
                    error.kind(),
                    std::io::ErrorKind::BrokenPipe | std::io::ErrorKind::ConnectionReset
                ));
                break;
            }
        }

        let mut resp = Vec::new();
        let read = tokio::time::timeout(Duration::from_secs(2), s.read_to_end(&mut resp)).await;
        assert!(read.is_ok(), "server should close connection promptly");
        assert!(
            resp.is_empty(),
            "server should drop request exceeding header cap without response"
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn http_server_drops_connection_exceeding_total_request_timeout() {
        let nf = Arc::new(ListenerMetrics::new("netflow", "0.0.0.0:2055".into()));
        let addr = spawn_test_server(vec![nf]).await;

        let mut s = TcpStream::connect(addr).await.unwrap();
        s.write_all(b"GET /metrics HTTP/1.1\r\n").await.unwrap();

        // Send headers slowly with 1.8s delay between them.
        // Each line is within READ_TIMEOUT (3s), but lines take > TOTAL_REQUEST_TIMEOUT (5s).
        for i in 0..4 {
            tokio::time::sleep(Duration::from_millis(1800)).await;
            let h = format!("X-Slow-Header-{}: test\r\n", i);
            if s.write_all(h.as_bytes()).await.is_err() {
                // Connection was already closed by server due to TOTAL_REQUEST_TIMEOUT
                break;
            }
        }

        let mut resp = Vec::new();
        let _ = s.read_to_end(&mut resp).await;
        assert!(
            resp.is_empty(),
            "server should drop slowloris request exceeding total timeout"
        );
    }
}

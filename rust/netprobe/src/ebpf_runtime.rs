use anyhow::{Context, Result};
use aya::{
    Ebpf,
    maps::{HashMap as AyaHashMap, ProgramArray},
    programs::{
        KProbe, SchedClassifier, TcAttachType, TracePoint, Xdp, XdpFlags, tc,
        tc::SchedClassifierLinkId,
    },
};
use nix::libc;
use tokio::sync::broadcast;

use std::{
    collections::{HashMap, HashSet, VecDeque},
    ffi::CStr,
    io, mem,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use crate::{
    af_xdp::{self, DEFAULT_REDIRECT_BUDGET},
    af_xdp_classifier::AfXdpClassifierRuntime,
    attribution::{
        AyaAttributionReader, FlowAttributionRuntime, FlowAttributionRuntimeConfig,
        ProcessSnapshotSender,
    },
    census::DeviceCensusRuntime,
    config::Config,
    ebpf_loader::load_netprobe_ebpf,
    event_queue::EventSender,
    external_flow::SharedExternalFlowMatcher,
    fingerprint::{FingerprintAccumulator, P0fSignatureRuntime},
    kernel::ensure_supported_kernel,
    kernel_layout::{InetSockSetStateLayout, detect_inet_sock_set_state_layout},
    mdns::runtime::MdnsRuntime,
    metrics::Metrics,
    packet_tap::PacketTapConsumers,
    proto::netprobe::{
        DeviceCensusSnapshot, DpiEvent, FingerprintEvent, FlowAttributionEvent, MdnsSnapshot,
    },
    runtime_config::{DpiEventGate, FingerprintEventGate},
};

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct InterfaceConfig {
    enabled: u32,
    redirect_budget: u32,
    flags: u32,
    xsk_queue_count: u32,
}

// SAFETY: InterfaceConfig is #[repr(C)] and contains only u32 integer fields. It
// matches the eBPF-side InterfaceConfig map value ABI exactly and has no padding
// that can contain references or invalid bit patterns.
unsafe impl aya::Pod for InterfaceConfig {}

// Must match INTERFACE_FLAG_TC_TAP and TC_TAIL_PACKET_TAP in
// rust/netprobe/ebpf/src/lib.rs.
const INTERFACE_FLAG_TC_TAP: u32 = 1 << 0;
const TC_TAIL_PACKET_TAP: u32 = 1;
const SAMPLING_MIN_BUDGET: u32 = 1;
const SAMPLING_CPU_PRESSURE_THRESHOLD: f64 = 5.0;
const SAMPLING_WINDOW: Duration = Duration::from_secs(30);
const SAMPLING_INTERVAL: Duration = Duration::from_secs(5);

#[derive(Clone, Debug, Eq, PartialEq)]
struct AllowlistInterface {
    interface: af_xdp::AfXdpInterface,
    flags: u32,
}

pub struct NetprobeEbpfRuntime {
    // The packet-capture / DPI / fingerprint / adaptive sampling runtimes only run
    // when at least one capture interface is configured. In attribution-only mode
    // they are absent, so netprobe stays bounded and never touches the data path.
    _classifier_runtime: Option<AfXdpClassifierRuntime>,
    _p0f_runtime: Option<P0fSignatureRuntime>,
    _census_runtime: Option<DeviceCensusRuntime>,
    _mdns_runtime: Option<MdnsRuntime>,
    _attribution_runtime: FlowAttributionRuntime,
    _sampling_runtime: Option<AdaptiveSamplingRuntime>,
    // In attribution-only mode we don't run the fingerprint/DPI producers, but the
    // IPC server streams those event types to the agent; dropping the senders would
    // close those channels and disconnect the agent. Hold them open (no producer).
    _fingerprint_keepalive: Option<broadcast::Sender<FingerprintEvent>>,
    _dpi_keepalive: Option<broadcast::Sender<DpiEvent>>,
    vanished_interfaces: Vec<String>,
    disabled_interfaces: Vec<String>,
    payload_unavailable_interfaces: Vec<String>,
    _ebpf: Ebpf,
}

impl NetprobeEbpfRuntime {
    #[allow(clippy::too_many_arguments)]
    pub fn start(
        object_path: &Path,
        config: &Config,
        metrics: Metrics,
        fingerprint_events: broadcast::Sender<FingerprintEvent>,
        dpi_events: broadcast::Sender<DpiEvent>,
        flow_attribution_events: Option<EventSender<Arc<FlowAttributionEvent>>>,
        process_snapshots: ProcessSnapshotSender,
        census_snapshots: broadcast::Sender<DeviceCensusSnapshot>,
        mdns_snapshots: broadcast::Sender<MdnsSnapshot>,
        external_flow_matcher: SharedExternalFlowMatcher,
        fingerprint_gate: Arc<std::sync::Mutex<FingerprintEventGate>>,
        dpi_gate: Arc<DpiEventGate>,
        default_route_carriers: DefaultRouteCarriers,
    ) -> Result<Self> {
        let kernel = ensure_supported_kernel()?;
        log::info!(
            "netprobe eBPF capture kernel check passed: {}",
            kernel.release
        );
        let mut ebpf = load_netprobe_ebpf(object_path, config)?;
        // Attach the global socket-lifecycle attribution probes. These populate
        // the flow_to_pid / process_info maps the FlowAttributionRuntime polls.
        // They are GLOBAL kernel hooks (not per-interface), so flow attribution
        // works regardless of capture_interfaces and independently of the
        // AF_XDP/XDP/TC packet-capture path. Previously these programs were
        // compiled into the object but never loaded/attached, so flow_to_pid
        // stayed empty and no FlowAttributionEvent was ever emitted.
        let tcp_layout = match attach_attribution_probes(&mut ebpf) {
            Ok(layout) => layout,
            Err(err) => {
                metrics.inc_attribution_stage("program_attach", "tcp", "failed");
                return Err(err);
            }
        };
        metrics.inc_attribution_stage("program_attach", "tcp", "ready");
        metrics.inc_attribution_stage("tracepoint_layout", "tcp", tcp_layout.metric_outcome());
        // Flow attribution (kprobe-driven) runs in EVERY mode, before and
        // independently of the packet-capture data path.
        let attribution_reader = match AyaAttributionReader::from_ebpf(&mut ebpf) {
            Ok(reader) => {
                metrics.inc_attribution_stage("ring_reader", "tcp", "ready");
                reader
            }
            Err(err) => {
                metrics.inc_attribution_stage("ring_reader", "tcp", "failed");
                return Err(err);
            }
        };
        let attribution_runtime = FlowAttributionRuntime::start(
            attribution_reader,
            flow_attribution_events,
            process_snapshots,
            external_flow_matcher,
            metrics.clone(),
            flow_attribution_runtime_config(config),
        )?;
        metrics.inc_attribution_stage("userspace_runtime", "tcp", "ready");

        if config.capture_interfaces.is_empty() {
            // Attribution-only mode: no capture interface configured. Run ONLY the
            // global kprobe attribution path — no TC/XDP/AF_XDP (so no host-NIC
            // black-hole) and no fingerprint/DPI/sampling runtimes (so no busy-poll
            // CPU or spurious events). netprobe stays a bounded, well-behaved daemon
            // whether or not the agent is connected. The fingerprint/DPI IPC senders
            // are held open (no producer) so those agent streams don't close.
            return Ok(Self::attribution_only(
                ebpf,
                attribution_runtime,
                fingerprint_events,
                dpi_events,
                "0 capture interfaces",
            ));
        }

        // A capture failure on a host whose default route is one of the capture
        // interfaces must never take down kprobe flow attribution.
        let mut default_route_capture = false;
        let mut vanished_interfaces = Vec::new();
        match start_capture(
            &mut ebpf,
            config,
            default_route_carriers,
            &mut default_route_capture,
            &mut vanished_interfaces,
            metrics,
            fingerprint_events.clone(),
            dpi_events.clone(),
            census_snapshots,
            mdns_snapshots,
            fingerprint_gate,
            dpi_gate,
        ) {
            Ok(capture) => Ok(Self {
                _classifier_runtime: capture.classifier_runtime,
                _p0f_runtime: Some(capture.p0f_runtime),
                _census_runtime: Some(capture.census_runtime),
                _mdns_runtime: capture.mdns_runtime,
                _attribution_runtime: attribution_runtime,
                _sampling_runtime: Some(capture.sampling_runtime),
                _fingerprint_keepalive: None,
                _dpi_keepalive: capture.dpi_keepalive,
                vanished_interfaces,
                disabled_interfaces: capture.disabled_interfaces,
                payload_unavailable_interfaces: capture.payload_unavailable_interfaces,
                _ebpf: ebpf,
            }),
            Err(err) if default_route_capture => {
                log::warn!(
                    "netprobe default-route capture initialization failed: {err:#}; kprobe flow attribution remains active"
                );
                unload_capture_programs(&mut ebpf);
                let mut runtime = Self::attribution_only(
                    ebpf,
                    attribution_runtime,
                    fingerprint_events,
                    dpi_events,
                    "default-route capture initialization failed",
                );
                runtime.disabled_interfaces =
                    disabled_after_fallback(&config.capture_interfaces, &vanished_interfaces);
                runtime.vanished_interfaces = vanished_interfaces;
                Ok(runtime)
            }
            Err(err) => Err(err),
        }
    }

    fn attribution_only(
        ebpf: Ebpf,
        attribution_runtime: FlowAttributionRuntime,
        fingerprint_events: broadcast::Sender<FingerprintEvent>,
        dpi_events: broadcast::Sender<DpiEvent>,
        reason: &str,
    ) -> Self {
        log::info!(
            "netprobe attribution-only mode ({reason}): kprobe flow attribution active; packet capture, DPI, fingerprinting, and AF_XDP are disabled"
        );
        Self {
            _classifier_runtime: None,
            _p0f_runtime: None,
            _census_runtime: None,
            _mdns_runtime: None,
            _attribution_runtime: attribution_runtime,
            _sampling_runtime: None,
            _fingerprint_keepalive: Some(fingerprint_events),
            _dpi_keepalive: Some(dpi_events),
            vanished_interfaces: Vec::new(),
            disabled_interfaces: Vec::new(),
            payload_unavailable_interfaces: Vec::new(),
            _ebpf: ebpf,
        }
    }

    /// Configured interfaces that disappeared before they could be resolved
    /// at startup and were left out of capture.
    pub fn vanished_interfaces(&self) -> &[String] {
        &self.vanished_interfaces
    }

    /// Configured interfaces that exist but whose capture setup failed and was
    /// disabled at startup.
    pub fn disabled_interfaces(&self) -> &[String] {
        &self.disabled_interfaces
    }

    /// TC tap interfaces still captured whose packet tap failed to start, so
    /// DPI and payload fingerprinting are unavailable on them.
    pub fn payload_unavailable_interfaces(&self) -> &[String] {
        &self.payload_unavailable_interfaces
    }
}

struct CaptureRuntimes {
    disabled_interfaces: Vec<String>,
    payload_unavailable_interfaces: Vec<String>,
    classifier_runtime: Option<AfXdpClassifierRuntime>,
    p0f_runtime: P0fSignatureRuntime,
    census_runtime: DeviceCensusRuntime,
    mdns_runtime: Option<MdnsRuntime>,
    sampling_runtime: AdaptiveSamplingRuntime,
    dpi_keepalive: Option<broadcast::Sender<DpiEvent>>,
}

#[allow(clippy::too_many_arguments)]
fn start_capture(
    ebpf: &mut Ebpf,
    config: &Config,
    startup_carriers: DefaultRouteCarriers,
    default_route_capture: &mut bool,
    vanished_interfaces: &mut Vec<String>,
    metrics: Metrics,
    fingerprint_events: broadcast::Sender<FingerprintEvent>,
    dpi_events: broadcast::Sender<DpiEvent>,
    census_snapshots: broadcast::Sender<DeviceCensusSnapshot>,
    mdns_snapshots: broadcast::Sender<MdnsSnapshot>,
    fingerprint_gate: Arc<std::sync::Mutex<FingerprintEventGate>>,
    dpi_gate: Arc<DpiEventGate>,
) -> Result<CaptureRuntimes> {
    let mut default_route_carriers = DefaultRouteCarriers::discover().merge(startup_carriers);
    *default_route_capture |=
        default_route_carriers.confirms_any_carrier(&config.capture_interfaces);
    let (interfaces, unresolved_mirrors, mirror_resolution) = resolve_capture_interfaces(
        &config.capture_interfaces,
        &default_route_carriers,
        vanished_interfaces,
        |name| af_xdp::resolve_interfaces(&[name.to_owned()]),
    )?;

    let fingerprint_accumulator = FingerprintAccumulator::default();
    let p0f_runtime = P0fSignatureRuntime::start_from_ebpf(
        fingerprint_interface_name(config),
        ebpf,
        fingerprint_events,
        fingerprint_gate,
        fingerprint_accumulator.clone(),
        metrics.clone(),
    )?;
    // Partition configured interfaces so default-route NICs use the safe
    // TC ingress+egress packet tap (always returning TC_ACT_OK, never XDP
    // redirect) while dedicated/mirror NICs keep AF_XDP capture. Mirrors are
    // re-checked against a fresh discovery after their AF_XDP sockets bind and
    // immediately before XDP attaches; any that now carry a default route are
    // captured through the TC tap instead.
    let (mut tap_interfaces, candidate_mirrors) =
        partition_capture_interfaces(&interfaces, |name| default_route_carriers.contains(name));
    let mut binding = if candidate_mirrors.is_empty() {
        MirrorBinding {
            mirrors: Vec::new(),
            promoted: Vec::new(),
            confirmed: HashSet::new(),
            bound: Ok(None),
        }
    } else {
        start_mirror_af_xdp(ebpf, &candidate_mirrors)
    };
    let has_carrier_tap = adopt_binding_carriers(
        &mut default_route_carriers,
        &mut tap_interfaces,
        &mut binding,
    );
    *default_route_capture |= has_carrier_tap;

    // Passive device census: consumes the l2_observations ring the TC
    // ingress classifier feeds. Started after binding has settled which
    // interfaces carry the default route, and before the allowlist is
    // populated so no observation is produced before there is a reader.
    let observing_interface = observing_interface_name(&interfaces, &default_route_carriers);
    let census_runtime = match DeviceCensusRuntime::start_from_ebpf(
        observing_interface.clone(),
        ebpf,
        census_snapshots,
    )
    .context("failed to start passive device census runtime")
    {
        Ok(runtime) => runtime,
        Err(err) => {
            unload_xdp_program(ebpf);
            return Err(err);
        }
    };

    // The mDNS collector is optional in the strong sense: it identifies
    // devices the census has already found, so losing it costs device TYPE
    // and nothing else. It must never be able to take down the census that
    // supplies the MAC binding it enriches.
    let mdns_runtime =
        match MdnsRuntime::start_from_ebpf(observing_interface, ebpf, mdns_snapshots.clone()) {
            Ok(runtime) => Some(runtime),
            Err(err) => {
                log::warn!("netprobe mDNS collector disabled: {err:#}");
                None
            }
        };
    let mdns_status = if mdns_runtime.is_some() {
        "mDNS active"
    } else {
        "mDNS unavailable"
    };

    let tap_names = interface_names(&tap_interfaces);
    let mirror_names = interface_names(&binding.mirrors);
    let mut disabled_interfaces: Vec<String> = unresolved_mirrors
        .iter()
        .filter(|name| !vanished_interfaces.contains(name))
        .cloned()
        .collect();
    if let Err(err) =
        isolate_unresolved_mirrors(has_carrier_tap, &unresolved_mirrors, mirror_resolution)
    {
        unload_xdp_program(ebpf);
        return Err(err);
    }

    // In mixed mode, a mirror failure disables only the mirror path, leaving
    // default-route capture as it is.
    let (mut active_af_xdp_interfaces, mut af_xdp_consumers) =
        match isolate_mirror_setup(has_carrier_tap, &mirror_names, || binding.bound) {
            Ok(Some(Some((consumers, _)))) => (binding.mirrors, Some(consumers)),
            Ok(Some(None)) => (Vec::new(), None),
            Ok(None) => {
                unload_xdp_program(ebpf);
                disabled_interfaces.extend(mirror_names);
                (Vec::new(), None)
            }
            Err(err) => {
                unload_xdp_program(ebpf);
                return Err(err);
            }
        };

    // Start the TC packet tap consumer BEFORE populating interface_allowlist
    // and tc_tail_calls so no sample is emitted without a reader, and so a
    // perf-buffer failure degrades cleanly to census + mDNS + p0f + kprobe
    // attribution without turning on an unread tap stage.
    let mut packet_tap_consumers = if !tap_interfaces.is_empty() {
        match PacketTapConsumers::start_from_ebpf(ebpf, &tap_interfaces, metrics.clone()) {
            Ok(consumers) => Some(consumers),
            Err(err) => {
                log::warn!(
                    "netprobe TC packet tap disabled on {}: {err:#}; census, p0f, and kprobe flow attribution remain active; {}",
                    tap_names.join(","),
                    mdns_status
                );
                None
            }
        }
    } else {
        None
    };
    let tap_active = packet_tap_consumers.is_some();
    let mut payload_unavailable_interfaces = Vec::new();

    // Load tail-call targets and populate tc_tail_calls BEFORE attaching the
    // TC classifiers so every ingress/egress packet reaches p0f (and, when
    // tap_active, the TC packet tap).
    let (carrier_tap_names, conservative_tap_names): (Vec<String>, Vec<String>) = tap_names
        .iter()
        .cloned()
        .partition(|name| default_route_carriers.is_confirmed_carrier(name));
    let tc_setup = setup_tc_tail_calls(ebpf, tap_active).and_then(|()| {
        attach_capture_tc_programs(
            ebpf,
            &carrier_tap_names,
            &conservative_tap_names,
            &interface_names(&active_af_xdp_interfaces),
        )
    });
    match tc_setup {
        Ok((conservative_active, mirror_active)) => {
            if !conservative_active {
                tap_interfaces.retain(|interface| {
                    default_route_carriers.is_confirmed_carrier(&interface.name)
                });
                disabled_interfaces.extend(conservative_tap_names);
            }
            if !mirror_active {
                af_xdp_consumers = None;
                unload_xdp_program(ebpf);
                disabled_interfaces.extend(interface_names(&active_af_xdp_interfaces));
                active_af_xdp_interfaces.clear();
            }
        }
        Err(err) => {
            unload_xdp_program(ebpf);
            return Err(err);
        }
    }
    let tap_names = interface_names(&tap_interfaces);
    if !tap_active {
        payload_unavailable_interfaces.clone_from(&tap_names);
    }
    let active_af_xdp_names = interface_names(&active_af_xdp_interfaces);

    let allowlist_entries =
        build_allowlist_entries(&tap_interfaces, &active_af_xdp_interfaces, tap_active);
    let interface_allowlist = match populate_interface_allowlist(ebpf, &allowlist_entries) {
        Ok(map) => Arc::new(Mutex::new(map)),
        Err(err) => {
            unload_xdp_program(ebpf);
            return Err(err);
        }
    };
    let sampler_allowlist = Arc::clone(&interface_allowlist);
    let sampler_entries = allowlist_entries.clone();

    let started = (|ebpf: &mut Ebpf| -> Result<_> {
        let sampling_runtime =
            AdaptiveSamplingRuntime::start(sampler_allowlist, sampler_entries, metrics.clone())
                .context("failed to start adaptive sampling runtime")?;
        let mut streams = Vec::new();
        if let Some(consumers) = packet_tap_consumers.as_mut() {
            streams.extend(consumers.take_streams());
        }
        if let Some(consumers) = af_xdp_consumers.as_mut() {
            streams.extend(consumers.take_streams());
        }

        let (classifier_runtime, dpi_keepalive) = if !streams.is_empty() {
            let runtime = AfXdpClassifierRuntime::start_from_streams(
                streams,
                af_xdp_consumers,
                packet_tap_consumers,
                ebpf,
                metrics,
                dpi_events,
                dpi_gate,
                fingerprint_accumulator,
            )?;
            (Some(runtime), None)
        } else {
            (None, Some(dpi_events))
        };

        // XDP redirect is strictly limited to non-default-route interfaces.
        if !active_af_xdp_names.is_empty() {
            log::info!(
                "netprobe AF_XDP capture active on {}: XDP redirect to AF_XDP (DPI and payload fingerprinting active; redirected ingress bypasses TC, so p0f, census, and mDNS do not observe it)",
                active_af_xdp_names.join(",")
            );
        }
        if !tap_names.is_empty() {
            if tap_active {
                log::info!(
                    "netprobe TC packet tap active on {}: default-route interface uses TC ingress+egress tap (DPI, fingerprinting, p0f, and census active; {mdns_status}; AF_XDP/XDP redirect skipped)",
                    tap_names.join(",")
                );
            } else {
                log::info!(
                    "netprobe default-route mode on {}: TC ingress/egress active (p0f, census, and kprobe flow attribution active; {mdns_status}; DPI packet tap unavailable; AF_XDP/XDP redirect skipped)",
                    tap_names.join(",")
                );
            }
        }
        Ok((sampling_runtime, classifier_runtime, dpi_keepalive))
    })(ebpf);
    let (sampling_runtime, classifier_runtime, dpi_keepalive) = match started {
        Ok(started) => started,
        Err(err) => {
            unload_xdp_program(ebpf);
            remove_allowlist_entries(
                &mut interface_allowlist
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner()),
                &allowlist_entries,
            );
            return Err(err);
        }
    };

    Ok(CaptureRuntimes {
        disabled_interfaces,
        payload_unavailable_interfaces,
        classifier_runtime,
        p0f_runtime,
        census_runtime,
        mdns_runtime,
        sampling_runtime,
        dpi_keepalive,
    })
}

fn flow_attribution_runtime_config(config: &Config) -> FlowAttributionRuntimeConfig {
    FlowAttributionRuntimeConfig {
        process_snapshot_interval: (config.process_snapshot_interval_s > 0)
            .then(|| Duration::from_secs(config.process_snapshot_interval_s)),
        resend_interval: (config.flow_attribution_resend_interval_s > 0)
            .then(|| Duration::from_secs(config.flow_attribution_resend_interval_s)),
    }
}

fn fingerprint_interface_name(config: &Config) -> String {
    match config.capture_interfaces.as_slice() {
        [interface] => interface.clone(),
        _ => "ebpf".to_owned(),
    }
}

// Configured interfaces reported disabled when capture falls back to
// attribution-only: every one except those confirmed to have disappeared.
fn disabled_after_fallback(configured: &[String], vanished: &[String]) -> Vec<String> {
    configured
        .iter()
        .filter(|name| !vanished.contains(name))
        .cloned()
        .collect()
}

// The interface census and mDNS observe on: the first resolved confirmed
// default-route carrier, else the first resolved interface.
fn observing_interface_name(
    interfaces: &[af_xdp::AfXdpInterface],
    carriers: &DefaultRouteCarriers,
) -> String {
    interfaces
        .iter()
        .find(|interface| carriers.is_confirmed_carrier(&interface.name))
        .or_else(|| interfaces.first())
        .map_or_else(|| "ebpf".to_owned(), |interface| interface.name.clone())
}

fn partition_capture_interfaces<F>(
    interfaces: &[af_xdp::AfXdpInterface],
    is_default_route: F,
) -> (Vec<af_xdp::AfXdpInterface>, Vec<af_xdp::AfXdpInterface>)
where
    F: Fn(&str) -> bool,
{
    let mut tap_interfaces = Vec::new();
    let mut af_xdp_interfaces = Vec::new();
    for interface in interfaces {
        if is_default_route(&interface.name) {
            tap_interfaces.push(interface.clone());
        } else {
            af_xdp_interfaces.push(interface.clone());
        }
    }
    (tap_interfaces, af_xdp_interfaces)
}

type ResolvedCaptureInterfaces = (Vec<af_xdp::AfXdpInterface>, Vec<String>, Result<()>);

// Resolves each configured interface on its own. A confirmed default-route
// carrier that cannot be resolved is fatal; any other unresolved interface is
// returned by name with the combined error so the caller can isolate it like
// any other mirror setup failure, even while incomplete discovery keeps every
// resolved interface off XDP. Returns the resolved interfaces, every
// unresolved name and the combined resolution error. Every interface found to
// no longer exist is appended to `vanished`, including a carrier whose loss is
// fatal.
fn resolve_capture_interfaces<R>(
    names: &[String],
    carriers: &DefaultRouteCarriers,
    vanished: &mut Vec<String>,
    resolve: R,
) -> Result<ResolvedCaptureInterfaces>
where
    R: Fn(&str) -> Result<Vec<af_xdp::AfXdpInterface>>,
{
    let mut interfaces = Vec::new();
    let mut unresolved = Vec::new();
    let mut errors = Vec::new();
    for name in names {
        match resolve(name) {
            Ok(resolved) => interfaces.extend(resolved),
            Err(err) => {
                if interface_vanished(&err) {
                    vanished.push(name.clone());
                }
                if carriers.is_confirmed_carrier(name) {
                    return Err(err.context("failed to resolve capture interfaces"));
                }
                unresolved.push(name.clone());
                errors.push(format!("{err:#}"));
            }
        }
    }
    let mirror_resolution = if errors.is_empty() {
        Ok(())
    } else {
        Err(anyhow::anyhow!(
            "failed to resolve mirror capture interfaces: {}",
            errors.join("; ")
        ))
    };
    Ok((interfaces, unresolved, mirror_resolution))
}

fn interface_vanished(err: &anyhow::Error) -> bool {
    err.chain().any(|cause| {
        cause.downcast_ref::<io::Error>().is_some_and(|err| {
            err.kind() == io::ErrorKind::NotFound || err.raw_os_error() == Some(libc::ENODEV)
        })
    })
}

// Folds the carriers confirmed and the mirrors promoted while binding into the
// startup state. Returns whether a resolved, confirmed default-route carrier is
// on the TC tap: only that permits isolating another interface's failure.
fn adopt_binding_carriers<C>(
    carriers: &mut DefaultRouteCarriers,
    tap_interfaces: &mut Vec<af_xdp::AfXdpInterface>,
    binding: &mut MirrorBinding<C>,
) -> bool {
    carriers
        .carriers
        .extend(std::mem::take(&mut binding.confirmed));
    tap_interfaces.append(&mut binding.promoted);
    tap_interfaces
        .iter()
        .any(|interface| carriers.is_confirmed_carrier(&interface.name))
}

// Interfaces that failed resolution are dropped with a warning only while a
// resolved, confirmed default-route carrier is on the TC tap; otherwise the
// failure is fatal.
fn isolate_unresolved_mirrors(
    has_carrier_tap: bool,
    unresolved: &[String],
    resolution: Result<()>,
) -> Result<()> {
    if unresolved.is_empty() {
        return Ok(());
    }
    isolate_mirror_setup(has_carrier_tap, unresolved, || resolution).map(|_| ())
}

fn isolate_mirror_setup<T, F>(
    has_tap_interfaces: bool,
    mirror_names: &[String],
    setup: F,
) -> Result<Option<T>>
where
    F: FnOnce() -> Result<T>,
{
    match setup() {
        Ok(value) => Ok(Some(value)),
        Err(err) if has_tap_interfaces => {
            log::warn!(
                "netprobe mirror capture disabled on {}: {err:#}; default-route interface capture is unaffected",
                mirror_names.join(",")
            );
            Ok(None)
        }
        Err(err) => Err(err),
    }
}

// Loads each TC classifier exactly once, then attaches it to three groups in
// order: confirmed default-route carriers, interfaces kept on the TC tap only
// because discovery was incomplete, and dedicated mirrors. A carrier attach
// failure is fatal. A later group's failure detaches only that group's links
// and is reported as inactive while a confirmed carrier remains attached;
// without one it is fatal. Returns (conservative tap active, mirrors active).
fn attach_capture_tc_programs<P: TcProgramSet>(
    programs: &mut P,
    carrier_names: &[String],
    conservative_names: &[String],
    mirror_names: &[String],
) -> Result<(bool, bool)> {
    for (name, _) in NETPROBE_TC_PROGRAMS {
        programs.load(name)?;
    }
    if !carrier_names.is_empty() {
        attach_tc_programs(programs, carrier_names)?;
    }
    let conservative_active = conservative_names.is_empty()
        || isolate_mirror_setup(!carrier_names.is_empty(), conservative_names, || {
            attach_tc_programs(programs, conservative_names)
        })?
        .is_some();
    let mirror_active = mirror_names.is_empty()
        || isolate_mirror_setup(!carrier_names.is_empty(), mirror_names, || {
            attach_tc_programs(programs, mirror_names)
        })?
        .is_some();
    Ok((conservative_active, mirror_active))
}

struct MirrorBinding<C> {
    mirrors: Vec<af_xdp::AfXdpInterface>,
    promoted: Vec<af_xdp::AfXdpInterface>,
    confirmed: HashSet<String>,
    bound: Result<Option<(C, DefaultRouteCarriers)>>,
}

// Binds consumers for the candidate mirrors, then re-discovers default routes
// whether or not binding succeeded. Mirrors that now carry a default route
// (every mirror, when discovery is incomplete) are moved to `promoted`; after a
// successful bind the remaining mirrors are bound again, so the returned
// carriers are no older than the final binding. A bind error is always kept,
// even when every mirror was promoted, so the caller decides whether a
// confirmed carrier permits isolating it. `confirmed` collects every confirmed carrier
// any of these discoveries found.
fn bind_mirrors_rechecking_routes<C, S, D>(
    candidates: &[af_xdp::AfXdpInterface],
    mut start: S,
    mut discover: D,
) -> MirrorBinding<C>
where
    S: FnMut(&[af_xdp::AfXdpInterface]) -> Result<C>,
    D: FnMut() -> DefaultRouteCarriers,
{
    let mut mirrors = candidates.to_vec();
    let mut promoted = Vec::new();
    let mut confirmed = HashSet::new();
    while !mirrors.is_empty() {
        let started = start(&mirrors);
        let carriers = discover();
        confirmed.extend(carriers.carriers.iter().cloned());
        let (protected, remaining) =
            partition_capture_interfaces(&mirrors, |name| carriers.contains(name));
        let consumers = match started {
            Ok(consumers) if protected.is_empty() => {
                return MirrorBinding {
                    mirrors,
                    promoted,
                    confirmed,
                    bound: Ok(Some((consumers, carriers))),
                };
            }
            Ok(consumers) => consumers,
            Err(err) => {
                promoted.extend(protected);
                return MirrorBinding {
                    mirrors: remaining,
                    promoted,
                    confirmed,
                    bound: Err(err),
                };
            }
        };
        drop(consumers);
        log::warn!(
            "netprobe default route now uses {}; capturing it through the TC tap instead of AF_XDP/XDP redirect",
            interface_names(&protected).join(",")
        );
        promoted.extend(protected);
        mirrors = remaining;
    }
    MirrorBinding {
        mirrors,
        promoted,
        confirmed,
        bound: Ok(None),
    }
}

fn start_mirror_af_xdp(
    ebpf: &mut Ebpf,
    candidates: &[af_xdp::AfXdpInterface],
) -> MirrorBinding<af_xdp::AfXdpConsumers> {
    let mut xsk_registry: Option<Arc<dyn af_xdp::XskSocketRegistry>> = None;
    let mut binding = bind_mirrors_rechecking_routes(
        candidates,
        |mirrors| {
            let registry = match &xsk_registry {
                Some(registry) => Arc::clone(registry),
                None => {
                    let registry: Arc<dyn af_xdp::XskSocketRegistry> =
                        Arc::new(af_xdp::AyaXskSocketRegistry::from_ebpf(ebpf)?);
                    xsk_registry = Some(Arc::clone(&registry));
                    registry
                }
            };
            populate_xsk_slot_bases(ebpf, mirrors)?;
            af_xdp::AfXdpConsumers::start_resolved_with_registry(mirrors, registry)
                .context("failed to start AF_XDP interface consumers")
        },
        DefaultRouteCarriers::discover,
    );
    if let Ok(Some((_, carriers))) = &binding.bound
        && let Err(err) = attach_xdp_program(ebpf, &interface_names(&binding.mirrors), carriers)
    {
        binding.bound = Err(err);
    }
    binding
}

fn interface_names(interfaces: &[af_xdp::AfXdpInterface]) -> Vec<String> {
    interfaces
        .iter()
        .map(|interface| interface.name.clone())
        .collect()
}

fn build_allowlist_entries(
    tap_interfaces: &[af_xdp::AfXdpInterface],
    af_xdp_interfaces: &[af_xdp::AfXdpInterface],
    tap_active: bool,
) -> Vec<AllowlistInterface> {
    let tap_flags = if tap_active { INTERFACE_FLAG_TC_TAP } else { 0 };
    let mut entries = Vec::with_capacity(tap_interfaces.len() + af_xdp_interfaces.len());
    for interface in tap_interfaces {
        entries.push(AllowlistInterface {
            interface: interface.clone(),
            flags: tap_flags,
        });
    }
    for interface in af_xdp_interfaces {
        entries.push(AllowlistInterface {
            interface: interface.clone(),
            flags: 0,
        });
    }
    entries
}

fn allowlist_entry_config(entry: &AllowlistInterface, budget: u32) -> InterfaceConfig {
    InterfaceConfig {
        enabled: 1,
        redirect_budget: budget,
        flags: entry.flags,
        xsk_queue_count: entry.interface.queue_count.get(),
    }
}

fn populate_xsk_slot_bases(ebpf: &mut Ebpf, interfaces: &[af_xdp::AfXdpInterface]) -> Result<()> {
    let mut map: AyaHashMap<_, u32, u32> = ebpf
        .map_mut("xsk_slot_bases")
        .ok_or_else(|| anyhow::anyhow!("xsk_slot_bases map is missing from netprobe eBPF object"))?
        .try_into()?;
    for (interface, base) in interfaces.iter().zip(af_xdp::xsk_slot_bases(interfaces)) {
        map.insert(interface.ifindex, base, 0).with_context(|| {
            format!(
                "failed to record xsk_sockets slot base for {}",
                interface.name
            )
        })?;
    }
    Ok(())
}

type InterfaceAllowlistMap = AyaHashMap<aya::maps::MapData, u32, InterfaceConfig>;

fn populate_interface_allowlist(
    ebpf: &mut Ebpf,
    entries: &[AllowlistInterface],
) -> Result<InterfaceAllowlistMap> {
    let map = ebpf.take_map("interface_allowlist").ok_or_else(|| {
        anyhow::anyhow!("interface_allowlist map is missing from netprobe eBPF object")
    })?;
    let mut map = AyaHashMap::try_from(map)?;

    for entry in entries {
        let config = allowlist_entry_config(entry, DEFAULT_REDIRECT_BUDGET);
        if let Err(err) = map.insert(entry.interface.ifindex, config, 0) {
            remove_allowlist_entries(&mut map, entries);
            return Err(err).with_context(|| {
                format!("failed to allow capture interface {}", entry.interface.name)
            });
        }
    }

    Ok(map)
}

fn remove_allowlist_entries(map: &mut InterfaceAllowlistMap, entries: &[AllowlistInterface]) {
    for entry in entries {
        if let Err(err) = map.remove(&entry.interface.ifindex) {
            log::debug!(
                "capture interface {} was not removed from interface_allowlist: {err}",
                entry.interface.name
            );
        }
    }
}

struct AdaptiveSamplingRuntime {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl AdaptiveSamplingRuntime {
    fn start(
        interface_allowlist: Arc<Mutex<InterfaceAllowlistMap>>,
        interfaces: Vec<AllowlistInterface>,
        metrics: Metrics,
    ) -> Result<Self> {
        metrics.set_sampling_budget(DEFAULT_REDIRECT_BUDGET);
        let stop = Arc::new(AtomicBool::new(false));
        let stop_worker = Arc::clone(&stop);
        let thread = thread::Builder::new()
            .name("netprobe-af-xdp-sampling".to_owned())
            .spawn(move || {
                let mut sampler = CpuWindowSampler::new();
                let mut budget = DEFAULT_REDIRECT_BUDGET;
                while !stop_worker.load(Ordering::Relaxed) {
                    if let Some(cpu_percent) = sampler.sample() {
                        let next_budget = next_sampling_budget(
                            budget,
                            sampler.window_duration(),
                            sampler.average_cpu_percent(),
                            cpu_percent,
                        );
                        if next_budget != budget {
                            budget = next_budget;
                            metrics.set_sampling_budget(budget);
                            if let Err(err) = update_sampling_budget(
                                &mut interface_allowlist
                                    .lock()
                                    .unwrap_or_else(|poisoned| poisoned.into_inner()),
                                &interfaces,
                                budget,
                            ) {
                                log::warn!("failed to update AF_XDP sampling budget: {err:#}");
                            }
                        }
                    }
                    thread::sleep(SAMPLING_INTERVAL);
                }
            })
            .context("failed to spawn AF_XDP adaptive sampling thread")?;

        Ok(Self {
            stop,
            thread: Some(thread),
        })
    }
}

impl Drop for AdaptiveSamplingRuntime {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take()
            && thread.join().is_err()
        {
            log::warn!("AF_XDP adaptive sampling thread panicked during shutdown");
        }
    }
}

fn update_sampling_budget(
    map: &mut InterfaceAllowlistMap,
    entries: &[AllowlistInterface],
    budget: u32,
) -> Result<()> {
    for entry in entries {
        let config = allowlist_entry_config(entry, budget);
        map.insert(entry.interface.ifindex, config, 0)
            .with_context(|| {
                format!(
                    "failed to update sampling budget for {}",
                    entry.interface.name
                )
            })?;
    }
    Ok(())
}

fn next_sampling_budget(
    current: u32,
    window_duration: Duration,
    average_cpu_percent: f64,
    latest_cpu_percent: f64,
) -> u32 {
    let pressure_sustained = window_duration >= SAMPLING_WINDOW
        && average_cpu_percent > SAMPLING_CPU_PRESSURE_THRESHOLD
        && latest_cpu_percent > SAMPLING_CPU_PRESSURE_THRESHOLD;
    if pressure_sustained {
        return current.saturating_sub(current / 2).max(SAMPLING_MIN_BUDGET);
    }
    if average_cpu_percent < SAMPLING_CPU_PRESSURE_THRESHOLD / 2.0 {
        return current.saturating_add(1).min(DEFAULT_REDIRECT_BUDGET);
    }
    current
}

struct CpuWindowSampler {
    previous_cpu_ticks: Option<u64>,
    previous_observed_at: Option<Instant>,
    samples: VecDeque<(Instant, f64)>,
    ticks_per_second: f64,
}

impl CpuWindowSampler {
    fn new() -> Self {
        Self {
            previous_cpu_ticks: None,
            previous_observed_at: None,
            samples: VecDeque::new(),
            ticks_per_second: ticks_per_second(),
        }
    }

    fn sample(&mut self) -> Option<f64> {
        let observed_at = Instant::now();
        let cpu_ticks = process_cpu_ticks().ok()?;
        let previous_ticks = self.previous_cpu_ticks;
        let previous_observed_at = self.previous_observed_at;
        self.previous_cpu_ticks = Some(cpu_ticks);
        self.previous_observed_at = Some(observed_at);
        let (Some(previous_ticks), Some(previous_observed_at)) =
            (previous_ticks, previous_observed_at)
        else {
            return None;
        };
        let elapsed = observed_at.duration_since(previous_observed_at);
        if elapsed.is_zero() || self.ticks_per_second <= 0.0 {
            return None;
        }
        let cpu_seconds = cpu_ticks.saturating_sub(previous_ticks) as f64 / self.ticks_per_second;
        let cpu_percent = (cpu_seconds / elapsed.as_secs_f64()) * 100.0;
        self.samples.push_back((observed_at, cpu_percent));
        while self.samples.front().is_some_and(|(sampled_at, _)| {
            observed_at.duration_since(*sampled_at) > SAMPLING_WINDOW
        }) {
            self.samples.pop_front();
        }
        Some(cpu_percent)
    }

    fn window_duration(&self) -> Duration {
        match (self.samples.front(), self.samples.back()) {
            (Some((first, _)), Some((last, _))) => last.duration_since(*first),
            _ => Duration::ZERO,
        }
    }

    fn average_cpu_percent(&self) -> f64 {
        if self.samples.is_empty() {
            return 0.0;
        }
        self.samples.iter().map(|(_, cpu)| *cpu).sum::<f64>() / self.samples.len() as f64
    }
}

fn ticks_per_second() -> f64 {
    let value = unsafe {
        // SAFETY: sysconf is thread-safe; _SC_CLK_TCK has no pointer arguments.
        libc::sysconf(libc::_SC_CLK_TCK)
    };
    if value > 0 { value as f64 } else { 100.0 }
}

fn process_cpu_ticks() -> Result<u64> {
    let stat = std::fs::read_to_string("/proc/self/stat")?;
    let close_paren = stat
        .rfind(')')
        .ok_or_else(|| anyhow::anyhow!("malformed /proc/self/stat: missing comm terminator"))?;
    let fields: Vec<&str> = stat[close_paren + 2..].split_whitespace().collect();
    let user_ticks = fields
        .get(11)
        .ok_or_else(|| anyhow::anyhow!("malformed /proc/self/stat: missing utime"))?
        .parse::<u64>()?;
    let system_ticks = fields
        .get(12)
        .ok_or_else(|| anyhow::anyhow!("malformed /proc/self/stat: missing stime"))?
        .parse::<u64>()?;
    Ok(user_ticks.saturating_add(system_ticks))
}

// Index in the tc_tail_calls ProgramArray; must match TC_TAIL_SYN_SIGNATURE in
// the eBPF source (rust/netprobe/ebpf/src/lib.rs).
const TC_TAIL_SYN_SIGNATURE: u32 = 0;

fn load_tail_call_fd(ebpf: &mut Ebpf, name: &str) -> Result<aya::programs::ProgramFd> {
    let program: &mut SchedClassifier = ebpf
        .program_mut(name)
        .ok_or_else(|| anyhow::anyhow!("{name} program is missing from netprobe eBPF object"))?
        .try_into()?;
    program
        .load()
        .with_context(|| format!("failed to load TC program {name}"))?;
    program
        .fd()
        .with_context(|| format!("{name} has no fd after load"))?
        .try_clone()
        .with_context(|| format!("failed to clone {name} fd"))
}

// Loads TC tail-call targets and registers their fds in tc_tail_calls so the
// TC classifiers can chain into them (each with its own 512-byte stack budget).
// The targets are loaded (verified) but never attached directly to a hook.
fn setup_tc_tail_calls(ebpf: &mut Ebpf, enable_packet_tap: bool) -> Result<()> {
    let syn_fd = load_tail_call_fd(ebpf, "netprobe_tc_syn_signature")?;
    let tap_fd = if enable_packet_tap {
        Some(load_tail_call_fd(ebpf, "netprobe_tc_packet_tap")?)
    } else {
        None
    };
    let mut jump_table: ProgramArray<_> = ebpf
        .map_mut("tc_tail_calls")
        .ok_or_else(|| anyhow::anyhow!("tc_tail_calls map is missing from netprobe eBPF object"))?
        .try_into()?;
    jump_table
        .set(TC_TAIL_SYN_SIGNATURE, &syn_fd, 0)
        .context("failed to register netprobe_tc_syn_signature in tc_tail_calls jump table")?;
    if let Some(tap_fd) = tap_fd {
        jump_table
            .set(TC_TAIL_PACKET_TAP, &tap_fd, 0)
            .context("failed to register netprobe_tc_packet_tap in tc_tail_calls jump table")?;
    }
    Ok(())
}

// Every netprobe TC classifier, with the attach point it belongs to.
//
// Kept as one list so a detach sweep cannot fall behind the attach path: adding
// a classifier here is what makes the stale-cleanup cover it.
const NETPROBE_TC_PROGRAMS: [(&str, TcAttachType); 2] = [
    ("netprobe_tc_ingress", TcAttachType::Ingress),
    ("netprobe_tc_egress", TcAttachType::Egress),
];

/// Detach netprobe TC classifiers left behind by a previous run.
///
/// Re-attaching without this LEAKS A FILTER PER RESTART. TC permits several
/// filters at the same priority, so a second attach stacks rather than
/// replacing, and the kernel then runs every copy on every frame.
///
/// Observed on a live host: three copies of `netprobe_tc_ingress` attached at
/// once after three restarts, two of them from an older build. Every frame was
/// processed by stale programs and the measured observation rate was
/// meaningless -- the leak corrupts measurements long before it exhausts
/// anything.
///
/// systemd restarts do not reliably drop the link, and the unit is
/// `Restart=always`, so this runs before every attach rather than only on a
/// clean start.
///
/// Best-effort by design: a failure to clean up must not stop netprobe from
/// starting, because a host with a stale filter and no running collector is
/// strictly worse than one with a duplicate.
fn detach_stale_tc_programs(interface: &str) {
    for (name, attach_type) in NETPROBE_TC_PROGRAMS {
        match tc::qdisc_detach_program(interface, attach_type, name) {
            Ok(()) => log::info!("detached a stale {name} from {interface}"),
            // NotFound simply means there was nothing stale to clean up.
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            Err(err) => log::warn!("could not detach a stale {name} from {interface}: {err}"),
        }
    }
}

fn unload_capture_programs(ebpf: &mut Ebpf) {
    for (name, _) in NETPROBE_TC_PROGRAMS {
        if let Some(program) = ebpf.program_mut(name)
            && let Ok(program) = <&mut SchedClassifier>::try_from(program)
            && let Err(err) = program.unload()
        {
            log::debug!("{name} was not unloaded during capture rollback: {err}");
        }
    }
    unload_xdp_program(ebpf);
}

fn unload_xdp_program(ebpf: &mut Ebpf) {
    if let Some(program) = ebpf.program_mut("netprobe_xdp_ingress")
        && let Ok(program) = <&mut Xdp>::try_from(program)
        && let Err(err) = program.unload()
    {
        log::debug!("netprobe_xdp_ingress was not unloaded during capture rollback: {err}");
    }
}

trait TcProgramSet {
    type Link;
    fn prepare_interface(&mut self, interface: &str) -> Result<()>;
    fn load(&mut self, name: &str) -> Result<()>;
    fn attach(
        &mut self,
        name: &str,
        interface: &str,
        attach_type: TcAttachType,
    ) -> Result<Self::Link>;
    fn detach(&mut self, name: &str, link: Self::Link);
}

impl TcProgramSet for Ebpf {
    type Link = SchedClassifierLinkId;

    fn prepare_interface(&mut self, interface: &str) -> Result<()> {
        ensure_clsact(interface)?;
        // Full-capture mode attaches TWO classifiers, and neither replaces a
        // previous copy of itself. Without this the leak is two filters per
        // restart rather than one.
        detach_stale_tc_programs(interface);
        Ok(())
    }

    fn load(&mut self, name: &str) -> Result<()> {
        tc_program(self, name)?
            .load()
            .with_context(|| format!("failed to load TC program {name}"))
    }

    fn attach(
        &mut self,
        name: &str,
        interface: &str,
        attach_type: TcAttachType,
    ) -> Result<Self::Link> {
        tc_program(self, name)?
            .attach(interface, attach_type)
            .with_context(|| format!("failed to attach {name} to {interface}"))
    }

    fn detach(&mut self, name: &str, link: Self::Link) {
        if let Err(err) =
            tc_program(self, name).and_then(|program| program.detach(link).map_err(Into::into))
        {
            log::warn!("failed to detach {name} during mirror rollback: {err:#}");
        }
    }
}

fn tc_program<'a>(ebpf: &'a mut Ebpf, name: &str) -> Result<&'a mut SchedClassifier> {
    Ok(ebpf
        .program_mut(name)
        .ok_or_else(|| anyhow::anyhow!("{name} program is missing from netprobe eBPF object"))?
        .try_into()?)
}

// Attaches the already-loaded TC classifiers to `interfaces`. On failure every
// link created by this call is detached, so a failed group leaves nothing
// behind while links of other groups stay attached.
fn attach_tc_programs<P: TcProgramSet>(programs: &mut P, interfaces: &[String]) -> Result<()> {
    for interface in interfaces {
        programs.prepare_interface(interface)?;
    }

    // Iterating the same list the detach sweep uses, rather than naming the two
    // classifiers again here. Naming them twice is how the sweep fell behind in
    // the first place: egress was added to the attach path and not to the
    // cleanup, so it leaked on every restart while ingress did not.
    let mut links = Vec::new();
    for (name, attach_type) in NETPROBE_TC_PROGRAMS {
        for interface in interfaces {
            match programs.attach(name, interface, attach_type) {
                Ok(link) => links.push((name, link)),
                Err(err) => {
                    for (name, link) in links {
                        programs.detach(name, link);
                    }
                    return Err(err);
                }
            }
        }
    }

    Ok(())
}

// Interfaces carrying the host's IPv4 or IPv6 default route, directly or as a
// lower device (VLAN parent, bond slave, ...) of an interface that does. Used
// to refuse attaching the consuming AF_XDP/XDP redirect to the host's
// primary/management path (which would black-hole connectivity). When IPv4
// default routes cannot be enumerated completely, the known carriers are kept
// but every interface is treated as a carrier so no XDP redirect is selected.
#[derive(Clone, Debug)]
pub struct DefaultRouteCarriers {
    carriers: HashSet<String>,
    complete: bool,
}

impl DefaultRouteCarriers {
    /// Discovers the default-route carriers among `interfaces`; with no
    /// capture interfaces there is nothing to protect and no routes are read.
    pub fn discover_for(interfaces: &[String]) -> Self {
        if interfaces.is_empty() {
            Self {
                carriers: HashSet::new(),
                complete: true,
            }
        } else {
            Self::discover()
        }
    }

    fn discover() -> Self {
        let (ifindexes, status) = ipv4_default_route_ifindexes_netlink();
        let ipv4 = ifindexes.into_iter().filter_map(ifindex_to_name).collect();
        Self::from_discovery(
            ipv4,
            status,
            ipv4_default_route_interfaces_proc,
            ipv6_default_route_interfaces(),
            sysfs_lower_devices,
        )
    }

    fn from_discovery<P, F>(
        mut interfaces: HashSet<String>,
        ipv4_status: io::Result<()>,
        proc_fallback: P,
        ipv6: HashSet<String>,
        lower_devices: F,
    ) -> Self
    where
        P: FnOnce() -> HashSet<String>,
        F: Fn(&str) -> Vec<String>,
    {
        let complete = match ipv4_status {
            Ok(()) => true,
            Err(err) => {
                log::warn!(
                    "netlink IPv4 default-route enumeration failed ({err}); falling back to /proc/net/route and treating every capture interface as a default-route interface (TC tap only, no XDP redirect)"
                );
                interfaces.extend(proc_fallback());
                false
            }
        };
        interfaces.extend(ipv6);
        Self {
            carriers: default_route_carriers(interfaces, lower_devices),
            complete,
        }
    }

    fn merge(mut self, other: Self) -> Self {
        self.carriers.extend(other.carriers);
        self.complete &= other.complete;
        self
    }

    fn contains(&self, interface: &str) -> bool {
        !self.complete || self.is_confirmed_carrier(interface)
    }

    pub fn is_confirmed_carrier(&self, interface: &str) -> bool {
        self.carriers.contains(interface)
    }

    // Whether a capture failure may fall back to attribution-only: only a
    // confirmed default-route carrier qualifies, never the conservative
    // treatment of every interface when discovery is incomplete.
    fn confirms_any_carrier(&self, interfaces: &[String]) -> bool {
        interfaces
            .iter()
            .any(|interface| self.is_confirmed_carrier(interface))
    }

    fn ensure_none_of(&self, interfaces: &[String]) -> Result<()> {
        if let Some(interface) = interfaces.iter().find(|name| self.contains(name)) {
            anyhow::bail!(
                "refusing to attach the netprobe AF_XDP/XDP redirect to '{interface}': it carries the host default route (or default routes could not be fully enumerated) and the redirect would black-hole host connectivity. Configure a dedicated or mirror capture interface instead."
            );
        }
        Ok(())
    }
}

fn ipv4_default_route_interfaces_proc() -> HashSet<String> {
    std::fs::read_to_string("/proc/net/route")
        .map(|contents| parse_proc_net_route_defaults(&contents))
        .unwrap_or_default()
}

// /proc/net/route columns: Iface Destination Gateway Flags RefCnt Use Metric
// Mask ... A default route has both Destination and Mask 00000000.
fn parse_proc_net_route_defaults(contents: &str) -> HashSet<String> {
    contents
        .lines()
        .skip(1)
        .filter_map(|line| {
            let fields: Vec<&str> = line.split_whitespace().collect();
            (fields.len() > 7 && fields[1] == "00000000" && fields[7] == "00000000")
                .then(|| fields[0].to_owned())
        })
        .collect()
}

fn ipv6_default_route_interfaces() -> HashSet<String> {
    let mut interfaces = HashSet::new();
    // IPv6: /proc/net/ipv6_route rows with a /0 prefix (dest len 00) are default.
    if let Ok(contents) = std::fs::read_to_string("/proc/net/ipv6_route") {
        for line in contents.lines() {
            let fields: Vec<&str> = line.split_whitespace().collect();
            if fields.len() >= 10 && fields[1] == "00" {
                interfaces.insert(fields[9].to_owned());
            }
        }
    }
    interfaces
}

fn ifindex_to_name(ifindex: u32) -> Option<String> {
    let mut buf = [0 as libc::c_char; libc::IF_NAMESIZE];
    // SAFETY: `buf` is a valid writable buffer of length IF_NAMESIZE.
    let ptr = unsafe { libc::if_indextoname(ifindex, buf.as_mut_ptr()) };
    if ptr.is_null() {
        return None;
    }
    // SAFETY: `if_indextoname` returns a NUL-terminated string inside `buf`.
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(str::to_owned)
}

// Returns every default-route ifindex discovered, plus whether discovery
// completed. On failure the ifindexes found before it are still returned.
fn ipv4_default_route_ifindexes_netlink() -> (Vec<u32>, io::Result<()>) {
    retry_interrupted_dump(dump_ipv4_default_route_ifindexes_once)
}

// An interrupted dump is retried once. A complete retry is authoritative; a
// failed retry keeps every ifindex either attempt found.
fn retry_interrupted_dump<F>(mut dump: F) -> (Vec<u32>, io::Result<()>)
where
    F: FnMut() -> (Vec<u32>, io::Result<()>),
{
    let (mut ifindexes, status) = dump();
    match status {
        Err(err) if err.kind() == io::ErrorKind::Interrupted => {
            let (retried, status) = dump();
            if status.is_ok() {
                return (retried, status);
            }
            ifindexes.extend(retried);
            (ifindexes, status)
        }
        status => (ifindexes, status),
    }
}

// A dump that fails part-way still contributes the routes and nexthop objects
// received before the failure; the failure marks discovery incomplete.
fn dump_ipv4_default_route_ifindexes_once() -> (Vec<u32>, io::Result<()>) {
    let mut routes = DefaultRoutes::default();
    let route_status = netlink_dump(&build_ipv4_route_dump_request(1), |msg_type, payload| {
        collect_default_route(msg_type, payload, &mut routes)
    });
    let (ifindexes, nexthop_status) = default_route_ifindexes(routes, || {
        let mut nexthops = HashMap::new();
        let status = netlink_dump(&build_nexthop_dump_request(2), |msg_type, payload| {
            collect_nexthop(msg_type, payload, &mut nexthops)
        });
        (nexthops, status)
    });
    (ifindexes, route_status.and(nexthop_status))
}

// Combines inline route interfaces with every nexthop object that resolves. A
// failed nexthop dump or an unresolvable reference marks discovery incomplete
// while all interfaces found are retained.
fn default_route_ifindexes<F>(routes: DefaultRoutes, dump_nexthops: F) -> (Vec<u32>, io::Result<()>)
where
    F: FnOnce() -> (HashMap<u32, NexthopObject>, io::Result<()>),
{
    let mut ifindexes = routes.ifindexes;
    if routes.nexthop_ids.is_empty() {
        return (ifindexes, Ok(()));
    }
    let (nexthops, dump_status) = dump_nexthops();
    let (resolved, status) = resolve_nexthop_ifindexes(&routes.nexthop_ids, &nexthops);
    ifindexes.extend(resolved);
    (ifindexes, dump_status.and(status))
}

fn netlink_dump<F: FnMut(u16, &[u8])>(request: &[u8], mut on_message: F) -> io::Result<()> {
    // SAFETY: creating a NETLINK_ROUTE socket takes only scalar constants.
    let raw_fd = unsafe {
        libc::socket(
            libc::AF_NETLINK,
            libc::SOCK_RAW | libc::SOCK_CLOEXEC,
            libc::NETLINK_ROUTE,
        )
    };
    if raw_fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `raw_fd` is a newly created valid socket descriptor owned here.
    let fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };

    let timeout = libc::timeval {
        tv_sec: 2,
        tv_usec: 0,
    };
    // SAFETY: `timeout` is a valid timeval matching SO_RCVTIMEO.
    let rc = unsafe {
        libc::setsockopt(
            fd.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&timeout as *const libc::timeval).cast(),
            mem::size_of::<libc::timeval>() as libc::socklen_t,
        )
    };
    if rc < 0 {
        return Err(io::Error::last_os_error());
    }

    let mut kernel_addr: libc::sockaddr_nl = unsafe { mem::zeroed() };
    kernel_addr.nl_family = libc::AF_NETLINK as libc::sa_family_t;
    // SAFETY: `request` and `kernel_addr` are valid initialized buffers.
    let sent = unsafe {
        libc::sendto(
            fd.as_raw_fd(),
            request.as_ptr().cast(),
            request.len(),
            0,
            (&kernel_addr as *const libc::sockaddr_nl).cast(),
            mem::size_of::<libc::sockaddr_nl>() as libc::socklen_t,
        )
    };
    if sent < 0 {
        return Err(io::Error::last_os_error());
    }
    if sent as usize != request.len() {
        return Err(io::Error::new(
            io::ErrorKind::WriteZero,
            "short write sending netlink dump request",
        ));
    }

    let mut buf = vec![0u8; 64 * 1024];
    loop {
        // SAFETY: `buf` is valid writable memory of length `buf.len()`.
        let n = unsafe { libc::recv(fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len(), 0) };
        if n < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "netlink dump ended before NLMSG_DONE",
            ));
        }
        if parse_netlink_dump(&buf[..n as usize], &mut on_message)? {
            return Ok(());
        }
    }
}

const NLMSG_HDRLEN: usize = 16;
const RTMSG_LEN: usize = 12;
const NHMSG_LEN: usize = 8;
const RTATTR_HDRLEN: usize = 4;
const RTNH_LEN: usize = 8;
const NEXTHOP_GRP_LEN: usize = 8;
// Linux UAPI values from linux/rtnetlink.h and linux/nexthop.h.
const RTA_NH_ID: u16 = 30;
const RTM_NEWNEXTHOP: u16 = 104;
const RTM_GETNEXTHOP: u16 = 106;
const NHA_ID: u16 = 1;
const NHA_GROUP: u16 = 2;
const NHA_OIF: u16 = 5;

fn netlink_align(len: usize) -> usize {
    (len + 3) & !3
}

fn build_netlink_dump_request(nlmsg_type: u16, seq: u32, family_header: &[u8]) -> Vec<u8> {
    let mut msg = vec![0u8; NLMSG_HDRLEN];
    let total_len = (NLMSG_HDRLEN + family_header.len()) as u32;
    let flags = (libc::NLM_F_REQUEST | libc::NLM_F_DUMP) as u16;
    msg[0..4].copy_from_slice(&total_len.to_ne_bytes());
    msg[4..6].copy_from_slice(&nlmsg_type.to_ne_bytes());
    msg[6..8].copy_from_slice(&flags.to_ne_bytes());
    msg[8..12].copy_from_slice(&seq.to_ne_bytes());
    // nlmsg_pid = 0 (kernel).
    msg.extend_from_slice(family_header);
    msg
}

fn build_ipv4_route_dump_request(seq: u32) -> Vec<u8> {
    // rtmsg: rtm_family = AF_INET, rtm_table = RT_TABLE_UNSPEC (all tables).
    let mut rtmsg = [0u8; RTMSG_LEN];
    rtmsg[0] = libc::AF_INET as u8;
    rtmsg[4] = libc::RT_TABLE_UNSPEC;
    build_netlink_dump_request(libc::RTM_GETROUTE, seq, &rtmsg)
}

fn build_nexthop_dump_request(seq: u32) -> Vec<u8> {
    // nhmsg: nh_family = AF_UNSPEC so groups and every family are dumped.
    build_netlink_dump_request(RTM_GETNEXTHOP, seq, &[0u8; NHMSG_LEN])
}

// Feeds every message in `stream` to `on_message`; returns true once
// NLMSG_DONE completes the dump successfully.
fn parse_netlink_dump<F: FnMut(u16, &[u8])>(stream: &[u8], mut on_message: F) -> io::Result<bool> {
    let mut offset = 0usize;

    while offset + NLMSG_HDRLEN <= stream.len() {
        let nlmsg_len =
            u32::from_ne_bytes(stream[offset..offset + 4].try_into().expect("4-byte slice"))
                as usize;
        let nlmsg_type = u16::from_ne_bytes(
            stream[offset + 4..offset + 6]
                .try_into()
                .expect("2-byte slice"),
        );
        let nlmsg_flags = u16::from_ne_bytes(
            stream[offset + 6..offset + 8]
                .try_into()
                .expect("2-byte slice"),
        );
        if nlmsg_len < NLMSG_HDRLEN || offset + nlmsg_len > stream.len() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "truncated netlink message",
            ));
        }
        if (nlmsg_flags & libc::NLM_F_DUMP_INTR as u16) != 0 {
            return Err(io::Error::from(io::ErrorKind::Interrupted));
        }

        let payload = &stream[offset + NLMSG_HDRLEN..offset + nlmsg_len];
        match i32::from(nlmsg_type) {
            libc::NLMSG_DONE => {
                // A dump that fails part-way ends with a negative status in
                // NLMSG_DONE; the routes before it are an incomplete set.
                if let Some(status) = read_u32(payload).map(|status| status as i32)
                    && status != 0
                {
                    return Err(io::Error::from_raw_os_error(-status));
                }
                return Ok(true);
            }
            libc::NLMSG_ERROR => {
                let errno = read_u32(payload).map(|errno| errno as i32).ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidData, "truncated NLMSG_ERROR payload")
                })?;
                if errno != 0 {
                    return Err(io::Error::from_raw_os_error(-errno));
                }
            }
            _ => on_message(nlmsg_type, payload),
        }

        let step = netlink_align(nlmsg_len);
        if step == 0 || offset.saturating_add(step) > stream.len() {
            break;
        }
        offset += step;
    }

    Ok(false)
}

fn for_each_rtattr<F: FnMut(u16, &[u8])>(attrs: &[u8], mut on_attr: F) {
    let mut offset = 0usize;
    while offset + RTATTR_HDRLEN <= attrs.len() {
        let rta_len =
            u16::from_ne_bytes(attrs[offset..offset + 2].try_into().expect("2-byte slice"))
                as usize;
        let rta_type = u16::from_ne_bytes(
            attrs[offset + 2..offset + 4]
                .try_into()
                .expect("2-byte slice"),
        );
        if rta_len < RTATTR_HDRLEN || offset + rta_len > attrs.len() {
            break;
        }
        on_attr(rta_type, &attrs[offset + RTATTR_HDRLEN..offset + rta_len]);
        let step = netlink_align(rta_len);
        if step == 0 || offset.saturating_add(step) > attrs.len() {
            break;
        }
        offset += step;
    }
}

fn read_u32(value: &[u8]) -> Option<u32> {
    Some(u32::from_ne_bytes(value.get(0..4)?.try_into().ok()?))
}

#[derive(Debug, Default)]
struct DefaultRoutes {
    ifindexes: Vec<u32>,
    nexthop_ids: Vec<u32>,
}

fn collect_default_route(msg_type: u16, payload: &[u8], out: &mut DefaultRoutes) {
    if msg_type != libc::RTM_NEWROUTE || payload.len() < RTMSG_LEN {
        return;
    }
    let rtm_family = payload[0];
    let rtm_dst_len = payload[1];
    let rtm_type = payload[7];
    // Include default routes across ALL routing tables (main, custom < 255 in
    // rtm_table, and extended policy tables >= 255 carried in RTA_TABLE).
    if rtm_family != libc::AF_INET as u8 || rtm_dst_len != 0 || rtm_type != libc::RTN_UNICAST {
        return;
    }

    for_each_rtattr(&payload[RTMSG_LEN..], |rta_type, value| match rta_type {
        libc::RTA_OIF => {
            if let Some(ifindex) = read_u32(value).filter(|ifindex| *ifindex > 0) {
                out.ifindexes.push(ifindex);
            }
        }
        libc::RTA_MULTIPATH => parse_multipath_ifindexes(value, &mut out.ifindexes),
        // Nexthop objects carry no inline OIF when nexthop_compat_mode is off;
        // they are resolved through RTM_GETNEXTHOP.
        RTA_NH_ID => {
            if let Some(id) = read_u32(value) {
                out.nexthop_ids.push(id);
            }
        }
        _ => {}
    });
}

fn parse_multipath_ifindexes(value: &[u8], out: &mut Vec<u32>) {
    let mut offset = 0usize;
    while offset + RTNH_LEN <= value.len() {
        let rtnh_len =
            u16::from_ne_bytes(value[offset..offset + 2].try_into().expect("2-byte slice"))
                as usize;
        if rtnh_len < RTNH_LEN || offset + rtnh_len > value.len() {
            break;
        }
        let ifindex = i32::from_ne_bytes(
            value[offset + 4..offset + 8]
                .try_into()
                .expect("4-byte slice"),
        );
        if ifindex > 0 {
            out.push(ifindex as u32);
        }
        let step = netlink_align(rtnh_len);
        if step == 0 || offset.saturating_add(step) > value.len() {
            break;
        }
        offset += step;
    }
}

#[derive(Debug, Default)]
struct NexthopObject {
    oif: Option<u32>,
    group: Vec<u32>,
}

fn collect_nexthop(msg_type: u16, payload: &[u8], out: &mut HashMap<u32, NexthopObject>) {
    if msg_type != RTM_NEWNEXTHOP || payload.len() < NHMSG_LEN {
        return;
    }
    let mut id = None;
    let mut nexthop = NexthopObject::default();
    for_each_rtattr(&payload[NHMSG_LEN..], |rta_type, value| match rta_type {
        NHA_ID => id = read_u32(value),
        NHA_OIF => nexthop.oif = read_u32(value).filter(|ifindex| *ifindex > 0),
        NHA_GROUP => nexthop.group.extend(
            value
                .as_chunks::<NEXTHOP_GRP_LEN>()
                .0
                .iter()
                .filter_map(|grp| read_u32(grp)),
        ),
        _ => {}
    });
    if let Some(id) = id {
        out.insert(id, nexthop);
    }
}

// Expands nexthop ids (and nested groups) into output interfaces. An id absent
// from the dump is an error so discovery is reported incomplete instead of
// silently leaving that default-route interface unprotected.
// Resolves every reachable nexthop object to its output interfaces. A missing
// object marks the result incomplete without discarding the interfaces the
// other objects resolved to.
fn resolve_nexthop_ifindexes(
    ids: &[u32],
    nexthops: &HashMap<u32, NexthopObject>,
) -> (Vec<u32>, io::Result<()>) {
    let mut ifindexes = Vec::new();
    let mut status = Ok(());
    let mut visited = HashSet::new();
    let mut pending = ids.to_vec();
    while let Some(id) = pending.pop() {
        if !visited.insert(id) {
            continue;
        }
        let Some(nexthop) = nexthops.get(&id) else {
            status = Err(io::Error::new(
                io::ErrorKind::NotFound,
                format!("default route nexthop object {id} is missing from the nexthop dump"),
            ));
            continue;
        };
        ifindexes.extend(nexthop.oif);
        pending.extend(&nexthop.group);
    }
    (ifindexes, status)
}

fn sysfs_lower_devices(interface: &str) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(Path::new("/sys/class/net").join(interface)) else {
        return Vec::new();
    };
    entries
        .filter_map(|entry| {
            let name = entry.ok()?.file_name().into_string().ok()?;
            name.strip_prefix("lower_").map(str::to_owned)
        })
        .collect()
}

fn default_route_carriers<F>(
    default_route_interfaces: HashSet<String>,
    lower_devices: F,
) -> HashSet<String>
where
    F: Fn(&str) -> Vec<String>,
{
    let mut carriers = HashSet::new();
    let mut pending: Vec<String> = default_route_interfaces.into_iter().collect();
    while let Some(interface) = pending.pop() {
        if carriers.insert(interface.clone()) {
            pending.extend(lower_devices(&interface));
        }
    }
    carriers
}

fn attach_xdp_program(
    ebpf: &mut Ebpf,
    interfaces: &[String],
    default_route_carriers: &DefaultRouteCarriers,
) -> Result<()> {
    // SAFETY GUARD (#3): the XDP program XDP_REDIRECTs ingress into the AF_XDP
    // XSKMAP, which CONSUMES the frame — the kernel network stack never sees it.
    // Attaching it to the host's primary/default-route NIC therefore black-holes
    // host connectivity (SSH, the agent's own gateway traffic, etc.). Refuse it;
    // only dedicated or mirror/SPAN interfaces should use XDP redirect.
    default_route_carriers.ensure_none_of(interfaces)?;
    let program: &mut Xdp = ebpf
        .program_mut("netprobe_xdp_ingress")
        .ok_or_else(|| {
            anyhow::anyhow!("netprobe_xdp_ingress program is missing from netprobe eBPF object")
        })?
        .try_into()?;
    program
        .load()
        .context("failed to load XDP program netprobe_xdp_ingress")?;

    for interface in interfaces {
        // Try native/driver XDP first; fall back to generic (SKB) mode for NICs
        // without native XDP support (e.g. virtio-net). AF_XDP capture works in
        // either mode via XDP_COPY; native is just higher throughput.
        match program.attach(interface, XdpFlags::default()) {
            Ok(_) => {}
            Err(err) => {
                log::warn!(
                    "native XDP attach failed on {interface} ({err:#}); retrying in SKB (generic) mode"
                );
                program
                    .attach(interface, XdpFlags::SKB_MODE)
                    .with_context(|| {
                        format!("failed to attach netprobe_xdp_ingress to {interface}")
                    })?;
            }
        }
    }

    Ok(())
}

// Load + attach the socket-lifecycle kprobes/kretprobe/tracepoint that emit
// FlowAttributionRecord -> flow_to_pid / process_info (rust/netprobe/ebpf/src/lib.rs).
// These are global kernel hooks, so they require no capture interface and never
// touch the host data path (unlike the AF_XDP/XDP redirect). aya keeps each link
// alive inside the owned `Ebpf`, so attribution persists for the runtime's life.
fn attach_attribution_probes(ebpf: &mut Ebpf) -> Result<InetSockSetStateLayout> {
    crate::kernel_layout::ensure_supported_sock_common_layout()?;
    // tcp_connect/inet_csk_listen_start/tcp_close/udp_sendmsg/udp_recvmsg are
    // kprobes; inet_csk_accept is a kretprobe. aya represents both as KProbe
    // and attaches by the program's section kind, so the same load/attach call
    // works for all of them.
    for name in [
        "tcp_connect",
        "inet_csk_accept",
        // Mandatory: it is the only source of a listening socket's owner, and
        // the listener inventory is empty without it.
        "inet_csk_listen_start",
        "tcp_close",
        "udp_sendmsg",
        "udp_recvmsg",
    ] {
        let program: &mut KProbe = ebpf
            .program_mut(name)
            .ok_or_else(|| anyhow::anyhow!("{name} probe is missing from netprobe eBPF object"))?
            .try_into()?;
        program
            .load()
            .with_context(|| format!("failed to load attribution probe {name}"))?;
        program
            .attach(name, 0)
            .with_context(|| format!("failed to attach attribution probe {name}"))?;
    }

    let tcp_layout = detect_inet_sock_set_state_layout()?;
    let tracepoint_program = tcp_layout.program_name();
    let tracepoint: &mut TracePoint = ebpf
        .program_mut(tracepoint_program)
        .ok_or_else(|| {
            anyhow::anyhow!(
                "TCP attribution unavailable: {tracepoint_program} is missing from netprobe eBPF object"
            )
        })?
        .try_into()?;
    tracepoint
        .load()
        .with_context(|| format!("failed to load attribution tracepoint {tracepoint_program}"))?;
    tracepoint
        .attach("sock", "inet_sock_set_state")
        .with_context(|| format!("failed to attach attribution tracepoint {tracepoint_program}"))?;

    for name in ["sched_process_exec", "sched_process_exit"] {
        let tracepoint: &mut TracePoint = ebpf
            .program_mut(name)
            .ok_or_else(|| {
                anyhow::anyhow!("{name} tracepoint is missing from netprobe eBPF object")
            })?
            .try_into()?;
        tracepoint
            .load()
            .with_context(|| format!("failed to load attribution tracepoint {name}"))?;
        tracepoint
            .attach("sched", name)
            .with_context(|| format!("failed to attach attribution tracepoint {name}"))?;
    }

    // Best-effort optional probes. ICMP echo: ping_v4_sendmsg / ping_v6_sendmsg
    // (dgram ICMP / ICMPv6) + raw_sendmsg / rawv6_sendmsg (raw). IPv6 UDP:
    // udpv6_sendmsg / udpv6_recvmsg — the v4 udp_* hooks attached mandatorily above
    // do NOT carry IPv6 UDP. These symbols depend on kernel config (e.g. IPv6
    // disabled) and may not exist, so attach best-effort: a missing optional hook
    // must NOT take down the core TCP/UDP attribution that just loaded.
    for name in [
        "ping_v4_sendmsg",
        "raw_sendmsg",
        "ping_v6_sendmsg",
        "rawv6_sendmsg",
        "udpv6_sendmsg",
        "udpv6_recvmsg",
    ] {
        if let Err(err) = attach_optional_probe(ebpf, name) {
            log::warn!("netprobe optional attribution probe {name} not attached: {err:#}");
        }
    }

    Ok(tcp_layout)
}

// Load + attach one best-effort optional kprobe (v4/v6 ICMP, IPv6 UDP). Returns
// Err (logged, non-fatal by the caller) if the program is missing, fails to load,
// or fails to attach — e.g. the kernel symbol does not exist on this build.
fn attach_optional_probe(ebpf: &mut Ebpf, name: &str) -> Result<()> {
    let program: &mut KProbe = ebpf
        .program_mut(name)
        .ok_or_else(|| anyhow::anyhow!("{name} probe is missing from netprobe eBPF object"))?
        .try_into()?;
    program
        .load()
        .with_context(|| format!("failed to load optional attribution probe {name}"))?;
    program
        .attach(name, 0)
        .with_context(|| format!("failed to attach optional attribution probe {name}"))?;
    Ok(())
}

#[cfg(all(test, target_os = "linux"))]
mod loaded_tcp_tests {
    use std::{
        fs,
        net::{Ipv4Addr, SocketAddrV4, TcpListener, TcpStream},
        path::{Path, PathBuf},
        sync::{Arc, mpsc},
        thread,
        time::{Duration, Instant, SystemTime, UNIX_EPOCH},
    };

    use anyhow::{Context, Result, bail};
    use aya::{EbpfLoader, maps::HashMap as AyaHashMap};
    use prometheus::{Encoder, TextEncoder};

    use super::attach_attribution_probes;
    use crate::{
        af_xdp_classifier::{FlowKey, canonical_flow_key},
        attribution::{
            AyaAttributionReader, FlowAttributionRuntime, FlowAttributionRuntimeConfig,
            FlowPidRecord,
        },
        event_queue,
        external_flow::SharedExternalFlowMatcher,
        metrics::Metrics,
        proto::netprobe::{FlowAttributionEvent, ProcessSnapshot},
    };

    const CAP_NET_ADMIN: u32 = 12;
    const CAP_PERFMON: u32 = 38;
    const CAP_BPF: u32 = 39;
    const TCP_ACCEPT_EVENT: u32 = 2;
    const EVENT_WAIT: Duration = Duration::from_secs(10);
    const SNAPSHOT_WAIT: Duration = Duration::from_secs(30);
    const SERVICE_TEST_PORT_START: u16 = 20_000;
    const SERVICE_TEST_PORT_END: u16 = 20_100;
    const TEST_PORT_START: u16 = 40_000;
    const TEST_PORT_END: u16 = 40_100;
    const EPHEMERAL_PORT_FLOOR: u16 = 32_768;

    /// Loads the production eBPF object and proves that real client and accepted
    /// server sockets reach the owner-resolved userspace event boundary.
    ///
    /// Run only through `//rust/netprobe:loaded_tcp_attribution_test` on a Linux
    /// worker granted CAP_BPF, CAP_PERFMON, and CAP_NET_ADMIN. The ordinary unit
    /// target leaves this ignored because an unprivileged skip would make the
    /// release gate lie.
    #[test]
    #[ignore = "requires Linux with CAP_BPF, CAP_PERFMON, and CAP_NET_ADMIN; run the dedicated Bazel target"]
    fn loaded_object_tcp_loopback_emits_owner_resolved_client_and_server_events() -> Result<()> {
        require_capability(CAP_NET_ADMIN, "CAP_NET_ADMIN")?;
        require_capability(CAP_BPF, "CAP_BPF")?;
        require_capability(CAP_PERFMON, "CAP_PERFMON")?;

        let object = PathBuf::from(
            std::env::var("NETPROBE_TEST_EBPF_OBJECT")
                .context("attach/readiness: NETPROBE_TEST_EBPF_OBJECT was not declared")?,
        );
        if !object.is_file() {
            bail!(
                "attach/readiness: declared production eBPF object is missing: {}",
                object.display()
            );
        }

        // Deliberately avoid the production pin directory: this test validates
        // the shipped object and runtime path without sharing map state with a
        // concurrently running netprobe daemon on a privileged verification host.
        let pin_directory = BpffsPinDirectory::create()?;
        let mut ebpf = EbpfLoader::new()
            .map_pin_path(pin_directory.path())
            .load_file(&object)
            .with_context(|| {
                format!(
                    "attach/readiness: load production object {} with isolated map pins under {}",
                    object.display(),
                    pin_directory.path().display()
                )
            })?;
        let layout = attach_attribution_probes(&mut ebpf)
            .context("attach/readiness: attach production attribution probes")?;
        // The layout detector attaches exactly one inet_sock_set_state variant.
        // Push the other through the same verifier too: the two are separate
        // programs sharing one out-of-line emitter, and #405 shipped for ten
        // releases because the variant a 6.8 kernel selects was never loaded
        // anywhere before release.
        for name in ["inet_sock_set_state", "inet_sock_set_state_rhel9"] {
            if name == layout.program_name() {
                continue;
            }
            let program: &mut aya::programs::TracePoint = ebpf
                .program_mut(name)
                .with_context(|| {
                    format!("verifier gate: {name} is missing from the production object")
                })?
                .try_into()
                .with_context(|| format!("verifier gate: {name} is not a tracepoint program"))?;
            program
                .load()
                .with_context(|| format!("verifier gate: the kernel rejected {name}"))?;
        }
        let flow_to_pid_map = ebpf.take_map("flow_to_pid").context(
            "close handling: production object is missing flow_to_pid for cleanup proof",
        )?;
        let socket_to_pid_map = ebpf.take_map("socket_to_pid").context(
            "close handling: production object is missing socket_to_pid for cleanup proof",
        )?;
        let flow_to_pid: AyaHashMap<_, FlowKey, FlowPidRecord> =
            AyaHashMap::try_from(flow_to_pid_map)
                .context("close handling: open flow_to_pid map")?;
        let socket_to_pid: AyaHashMap<_, u64, FlowPidRecord> =
            AyaHashMap::try_from(socket_to_pid_map)
                .context("close handling: open socket_to_pid map")?;

        let reader = AyaAttributionReader::from_ebpf(&mut ebpf)
            .context("drain_ring readiness: open production flow_events ring")?;
        let (event_tx, mut event_rx) = event_queue::bounded(1024);
        let (process_snapshot_tx, process_snapshot_rx) = tokio::sync::watch::channel(None);
        let metrics = Metrics::new().context("userspace readiness: create metrics registry")?;
        let runtime = FlowAttributionRuntime::start(
            reader,
            Some(event_tx),
            process_snapshot_tx,
            SharedExternalFlowMatcher::new(120_000),
            metrics.clone(),
            FlowAttributionRuntimeConfig {
                process_snapshot_interval: None,
                resend_interval: None,
            },
        )
        .context("drain_ring readiness: start production ring reader")?;

        // Give tracepoint/kprobe links and the reader thread a deterministic
        // readiness interval before generating the controlled stimulus.
        thread::sleep(Duration::from_millis(100));

        // The startup snapshot is read from procfs. Take it before binding, so the
        // test listener can reach a later snapshot only through the listen event.
        wait_for_snapshot(&process_snapshot_rx, "startup", |_| true)?;

        let listener = bind_test_listener()?;
        let listener_addr = listener
            .local_addr()
            .context("stimulus: read loopback listener address")?;
        let (accepted_tx, accepted_rx) = mpsc::sync_channel(1);
        let server = thread::spawn(move || -> Result<()> {
            let accept_tid = linux_tid()?;
            let accept_comm = task_comm(accept_tid)?;
            let (stream, _) = listener.accept().context("stimulus: accept loopback TCP")?;
            // The listener goes back to the test: it has to stay open until the
            // inventory has reported it.
            accepted_tx
                .send((stream, accept_tid, accept_comm, listener))
                .map_err(|_| anyhow::anyhow!("stimulus: accepted-stream receiver dropped"))?;
            Ok(())
        });

        let client_tid = linux_tid()?;
        let client_comm = task_comm(client_tid)?;
        let client = TcpStream::connect(listener_addr)
            .context("stimulus: complete loopback TCP client handshake")?;
        let client_addr = client
            .local_addr()
            .context("stimulus: read loopback client address")?;
        if client_addr.port() < EPHEMERAL_PORT_FLOOR {
            bail!(
                "stimulus: client port {} is outside the service-gate model; expected >= {EPHEMERAL_PORT_FLOOR}",
                client_addr.port()
            );
        }
        let (accepted, accept_tid, accept_comm, listener) = accepted_rx
            .recv_timeout(EVENT_WAIT)
            .context("stimulus: wait for accepted loopback socket")?;
        server
            .join()
            .map_err(|_| anyhow::anyhow!("stimulus: accept thread panicked"))??;

        let expected_tgid = std::process::id();
        let expected_uid = effective_uid()?;
        let deadline = Instant::now() + EVENT_WAIT;
        let mut observed = Vec::new();
        let mut client_event = None;
        let mut server_event = None;

        while Instant::now() < deadline && (client_event.is_none() || server_event.is_none()) {
            match event_rx.try_recv() {
                Ok(event) => {
                    if event.transport_protocol == "tcp" {
                        observed.push(event_summary(&event));
                    }
                    if owner_resolved(
                        &event,
                        client_tid,
                        expected_tgid,
                        expected_uid,
                        &client_comm,
                    ) && event.local_ip == Ipv4Addr::LOCALHOST.to_string()
                        && event.remote_ip == Ipv4Addr::LOCALHOST.to_string()
                        && event.local_port == u32::from(client_addr.port())
                        && event.remote_port == u32::from(listener_addr.port())
                    {
                        client_event = Some(Arc::clone(&event));
                    }
                    // The listen event put this socket in the listener inventory
                    // before the accept arrived, so the accept is reported for the
                    // service: its peer is coalesced away, not carried per connection.
                    if event.event_kind == TCP_ACCEPT_EVENT
                        && event.transport_protocol == "tcp"
                        && event.pid == accept_tid
                        && event.tgid == expected_tgid
                        && event.uid == expected_uid
                        && (event.comm == accept_comm
                            || process_comm().is_some_and(|comm| event.comm == comm))
                        && event.local_ip == Ipv4Addr::LOCALHOST.to_string()
                        && event.local_port == u32::from(listener_addr.port())
                        && event.remote_port == 0
                    {
                        server_event = Some(event);
                    }
                }
                Err(tokio::sync::mpsc::error::TryRecvError::Empty) => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(tokio::sync::mpsc::error::TryRecvError::Disconnected) => {
                    bail!("agent handoff: production event queue disconnected")
                }
            }
        }

        let Some(client_event) = client_event else {
            bail!(
                "kernel-to-ring/tuple/owner/event boundary: no owner-resolved outbound TCP event for 127.0.0.1:{} -> 127.0.0.1:{}; observed TCP events: {observed:?}",
                client_addr.port(),
                listener_addr.port()
            );
        };
        let Some(server_event) = server_event else {
            bail!(
                "kernel-to-ring/tuple/owner/event boundary: no owner-resolved, service-coalesced accepted TCP event for listener 127.0.0.1:{}; observed TCP events: {observed:?}",
                listener_addr.port()
            );
        };
        // The kernel gates on the connection's own tuple, whatever userspace
        // coalesced the event to.
        let server_gate_key = attribution_gate_key_for_tuple(listener_addr, client_addr)?;
        let server_socket_address = server_event.socket_address;
        assert_map_owner(
            &flow_to_pid,
            &server_gate_key,
            accept_tid,
            expected_tgid,
            "controlled flow gate before close",
        )?;
        assert_socket_owner(
            &socket_to_pid,
            server_socket_address,
            accept_tid,
            expected_tgid,
            "accepted socket before close",
        )?;

        let close_count_before = tcp_close_count(&metrics)?;
        drop(client);
        drop(accepted);

        let close_deadline = Instant::now() + EVENT_WAIT;
        while Instant::now() < close_deadline
            && (tcp_close_count(&metrics)? <= close_count_before
                || map_contains(&flow_to_pid, &server_gate_key)?
                || map_contains(&socket_to_pid, &server_socket_address)?)
        {
            thread::sleep(Duration::from_millis(10));
        }
        if tcp_close_count(&metrics)? <= close_count_before {
            bail!(
                "close handling: the controlled tuple did not advance the TCP close outcome from baseline {close_count_before}"
            );
        }
        if map_contains(&flow_to_pid, &server_gate_key)? {
            bail!("close handling: controlled accepted tuple retained its flow gate after close");
        }
        if map_contains(&socket_to_pid, &server_socket_address)? {
            bail!("close handling: controlled accepted socket retained its owner after close");
        }

        prove_service_gate_eviction_and_reuse(&flow_to_pid, expected_tgid, &mut event_rx)?;

        // Listener inventory. Nothing but the listen-time owner hook can name the
        // process behind a socket that never connected or accepted, so an
        // owner-resolved row here proves that hook, the state tracepoint and the
        // inventory together; its removal proves the close path.
        let listener_port = u32::from(listener_addr.port());
        let owned_listener = |snapshot: &ProcessSnapshot| {
            snapshot.entries.iter().any(|entry| {
                entry.local_port == listener_port
                    && entry.transport_protocol == "tcp"
                    && entry.tgid == expected_tgid
            })
        };
        wait_for_snapshot(&process_snapshot_rx, "open listener", owned_listener)?;
        drop(listener);
        wait_for_snapshot(&process_snapshot_rx, "closed listener", |snapshot| {
            snapshot
                .entries
                .iter()
                .all(|entry| entry.local_port != listener_port)
        })?;

        drop(runtime);
        drop(flow_to_pid);
        drop(socket_to_pid);
        drop(ebpf);
        pin_directory.cleanup()?;

        if client_event.local_port != u32::from(client_addr.port()) {
            bail!("internal test error: captured client event changed after selection");
        }

        eprintln!("loaded-object TCP attribution used {layout:?}");

        Ok(())
    }

    /// Waits for the current process snapshot to satisfy `accept`. Snapshots after
    /// the first are spaced by the inventory's coalescing interval, hence the
    /// longer wait.
    fn wait_for_snapshot(
        snapshots: &tokio::sync::watch::Receiver<Option<ProcessSnapshot>>,
        what: &str,
        accept: impl Fn(&ProcessSnapshot) -> bool,
    ) -> Result<()> {
        let deadline = Instant::now() + SNAPSHOT_WAIT;
        while Instant::now() < deadline {
            if snapshots.borrow().as_ref().is_some_and(&accept) {
                return Ok(());
            }
            thread::sleep(Duration::from_millis(50));
        }
        let seen = snapshots.borrow().as_ref().map(|snapshot| {
            snapshot
                .entries
                .iter()
                .map(|entry| {
                    format!(
                        "{}:{} tgid={}",
                        entry.local_ip, entry.local_port, entry.tgid
                    )
                })
                .collect::<Vec<_>>()
        });
        bail!(
            "listener inventory: no {what} snapshot within {SNAPSHOT_WAIT:?}; current snapshot: {seen:?}"
        )
    }

    fn owner_resolved(
        event: &FlowAttributionEvent,
        expected_tid: u32,
        expected_tgid: u32,
        expected_uid: u32,
        expected_comm: &str,
    ) -> bool {
        event.transport_protocol == "tcp"
            && event.local_port != 0
            && event.remote_port != 0
            && event.pid == expected_tid
            && event.tgid == expected_tgid
            && event.uid == expected_uid
            && (event.comm == expected_comm
                || process_comm().is_some_and(|comm| event.comm == comm))
    }

    /// The process's own name. An event carries the calling thread's name until
    /// the process details are read from procfs, and the process's name after;
    /// which one a given event has depends on whether an earlier event for this
    /// process (the listen, here) already triggered that read.
    fn process_comm() -> Option<String> {
        fs::read_to_string("/proc/self/comm")
            .ok()
            .map(|comm| comm.trim_end().to_string())
    }

    fn event_summary(event: &FlowAttributionEvent) -> String {
        format!(
            "kind={} {}:{} -> {}:{} pid={} tgid={} uid={} comm={}",
            event.event_kind,
            event.local_ip,
            event.local_port,
            event.remote_ip,
            event.remote_port,
            event.pid,
            event.tgid,
            event.uid,
            event.comm
        )
    }

    fn effective_uid() -> Result<u32> {
        let status = fs::read_to_string("/proc/self/status")
            .context("owner resolution: read /proc/self/status")?;
        status
            .lines()
            .find_map(|line| line.strip_prefix("Uid:"))
            .and_then(|values| values.split_whitespace().nth(1))
            .and_then(|value| value.parse().ok())
            .context("owner resolution: parse effective uid from /proc/self/status")
    }

    fn linux_tid() -> Result<u32> {
        // SAFETY: gettid takes no pointer arguments and has no memory-safety
        // preconditions. The positive kernel TID fits in u32 on Linux.
        let tid = unsafe { nix::libc::syscall(nix::libc::SYS_gettid) };
        u32::try_from(tid).context("owner resolution: gettid returned an invalid value")
    }

    fn task_comm(tid: u32) -> Result<String> {
        let path = format!("/proc/self/task/{tid}/comm");
        let comm = fs::read_to_string(&path)
            .with_context(|| format!("owner resolution: read expected task comm from {path}"))?;
        let comm = comm.trim_end_matches(['\r', '\n']).to_string();
        if comm.is_empty() {
            bail!("owner resolution: expected task comm from {path} was empty");
        }
        Ok(comm)
    }

    struct BpffsPinDirectory {
        path: PathBuf,
        cleaned: bool,
    }

    impl BpffsPinDirectory {
        fn create() -> Result<Self> {
            let root = Path::new("/sys/fs/bpf");
            let nonce = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .context("map isolation: system clock predates Unix epoch")?
                .as_nanos();
            let tid = linux_tid()?;
            for attempt in 0..32 {
                let path = root.join(format!(
                    "serviceradar-netprobe-loaded-test-{}-{tid}-{nonce}-{attempt}",
                    std::process::id()
                ));
                match fs::create_dir(&path) {
                    Ok(()) => {
                        return Ok(Self {
                            path,
                            cleaned: false,
                        });
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                    Err(error) => {
                        return Err(error).with_context(|| {
                            format!(
                                "map isolation: create unique bpffs pin directory {}",
                                path.display()
                            )
                        });
                    }
                }
            }
            bail!("map isolation: could not allocate a unique bpffs pin directory")
        }

        fn path(&self) -> &Path {
            &self.path
        }

        fn cleanup(mut self) -> Result<()> {
            fs::remove_dir_all(&self.path).with_context(|| {
                format!(
                    "map isolation: remove test bpffs pin directory {}",
                    self.path.display()
                )
            })?;
            self.cleaned = true;
            Ok(())
        }
    }

    impl Drop for BpffsPinDirectory {
        fn drop(&mut self) {
            if !self.cleaned
                && let Err(error) = fs::remove_dir_all(&self.path)
            {
                eprintln!(
                    "map isolation cleanup failed for {}: {error}",
                    self.path.display()
                );
            }
        }
    }

    fn bind_test_listener() -> Result<TcpListener> {
        for port in TEST_PORT_START..=TEST_PORT_END {
            match TcpListener::bind(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port)) {
                Ok(listener) => return Ok(listener),
                Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => continue,
                Err(error) => return Err(error).context("stimulus: bind loopback listener"),
            }
        }
        bail!("stimulus: no loopback test port available in {TEST_PORT_START}..={TEST_PORT_END}")
    }

    fn bind_service_test_listener() -> Result<TcpListener> {
        for port in SERVICE_TEST_PORT_START..=SERVICE_TEST_PORT_END {
            match TcpListener::bind(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port)) {
                Ok(listener) => return Ok(listener),
                Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => continue,
                Err(error) => return Err(error).context("service reuse: bind loopback listener"),
            }
        }
        bail!(
            "service reuse: no loopback test port available in {SERVICE_TEST_PORT_START}..={SERVICE_TEST_PORT_END}"
        )
    }

    fn prove_service_gate_eviction_and_reuse(
        flow_to_pid: &AyaHashMap<aya::maps::MapData, FlowKey, FlowPidRecord>,
        expected_tgid: u32,
        event_rx: &mut event_queue::EventReceiver<Arc<FlowAttributionEvent>>,
    ) -> Result<()> {
        let listener = bind_service_test_listener()?;
        let listener_addr = listener
            .local_addr()
            .context("service reuse: read listener address")?;
        let (accepted_tx, accepted_rx) = mpsc::sync_channel(1);
        let server = thread::spawn(move || -> Result<()> {
            let accept_tid = linux_tid()?;
            for attempt in 1..=2 {
                let (stream, peer_addr) = listener
                    .accept()
                    .with_context(|| format!("service reuse: accept attempt {attempt}"))?;
                accepted_tx
                    .send((stream, peer_addr, accept_tid))
                    .map_err(|_| {
                        anyhow::anyhow!("service reuse: accepted-stream receiver dropped")
                    })?;
            }
            Ok(())
        });

        let first_client = TcpStream::connect(listener_addr)
            .context("service reuse: first loopback TCP handshake")?;
        let first_client_addr = first_client
            .local_addr()
            .context("service reuse: first client address")?;
        if first_client_addr.port() < EPHEMERAL_PORT_FLOOR {
            bail!(
                "service reuse: first client port {} is below the service-gate floor {EPHEMERAL_PORT_FLOOR}",
                first_client_addr.port()
            );
        }
        let (first_accepted, first_peer_addr, accept_tid) = accepted_rx
            .recv_timeout(EVENT_WAIT)
            .context("service reuse: wait for first accepted socket")?;
        if first_peer_addr != first_client_addr {
            bail!(
                "service reuse: accepted peer {first_peer_addr} did not match client {first_client_addr}"
            );
        }
        let service_gate = attribution_gate_key_for_tuple(listener_addr, first_client_addr)?;
        wait_for_map_owner(
            flow_to_pid,
            &service_gate,
            accept_tid,
            expected_tgid,
            "service gate after first accept",
        )?;

        drop(first_client);
        drop(first_accepted);
        wait_for_map_absence(flow_to_pid, &service_gate, "service gate after first close")?;

        let second_client = TcpStream::connect(listener_addr)
            .context("service reuse: second loopback TCP handshake")?;
        let second_client_addr = second_client
            .local_addr()
            .context("service reuse: second client address")?;
        if second_client_addr.port() < EPHEMERAL_PORT_FLOOR {
            bail!(
                "service reuse: second client port {} is below the service-gate floor {EPHEMERAL_PORT_FLOOR}",
                second_client_addr.port()
            );
        }
        let (second_accepted, second_peer_addr, second_accept_tid) = accepted_rx
            .recv_timeout(EVENT_WAIT)
            .context("service reuse: wait for second accepted socket")?;
        if second_peer_addr != second_client_addr || second_accept_tid != accept_tid {
            bail!("service reuse: second accept did not run in the controlled accept thread");
        }
        let reused_gate = attribution_gate_key_for_tuple(listener_addr, second_client_addr)?;
        if reused_gate != service_gate {
            bail!("service reuse: service-coalesced gate changed across peer-port reuse");
        }
        wait_for_map_owner(
            flow_to_pid,
            &reused_gate,
            accept_tid,
            expected_tgid,
            "service gate after second accept",
        )?;

        drop(second_client);
        drop(second_accepted);
        server
            .join()
            .map_err(|_| anyhow::anyhow!("service reuse: accept thread panicked"))??;
        wait_for_map_absence(
            flow_to_pid,
            &service_gate,
            "service gate after second close",
        )?;

        // Discard the service-reuse events so this helper cannot leave the
        // bounded receiver full while waiting for close cleanup.
        while event_rx.try_recv().is_ok() {}
        Ok(())
    }

    fn attribution_gate_key_for_tuple(
        local: std::net::SocketAddr,
        remote: std::net::SocketAddr,
    ) -> Result<FlowKey> {
        let local_port = local.port();
        let remote_port = remote.port();
        let mut key = canonical_flow_key(local.ip(), remote.ip(), local_port, remote_port, 6)
            .context("close handling: canonicalize accepted tuple")?;
        if local_port < EPHEMERAL_PORT_FLOOR && remote_port >= EPHEMERAL_PORT_FLOOR {
            if key.endpoint_a_port == remote_port {
                key.endpoint_a_port = 0;
                key.endpoint_a_addr = [0; 16];
            } else if key.endpoint_b_port == remote_port {
                key.endpoint_b_port = 0;
                key.endpoint_b_addr = [0; 16];
            } else {
                bail!("close handling: remote endpoint missing from canonical key")
            }
        }
        Ok(key)
    }

    fn wait_for_map_owner(
        map: &AyaHashMap<aya::maps::MapData, FlowKey, FlowPidRecord>,
        key: &FlowKey,
        expected_tid: u32,
        expected_tgid: u32,
        stage: &str,
    ) -> Result<()> {
        let deadline = Instant::now() + EVENT_WAIT;
        while Instant::now() < deadline {
            match map.get(key, 0) {
                Ok(owner) if owner.pid == expected_tid && owner.tgid == expected_tgid => {
                    return Ok(());
                }
                Ok(_) | Err(aya::maps::MapError::KeyNotFound) => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(error) => {
                    return Err(error).with_context(|| {
                        format!("close handling: inspect {stage} while waiting for owner")
                    });
                }
            }
        }
        assert_map_owner(map, key, expected_tid, expected_tgid, stage)
    }

    fn wait_for_map_absence(
        map: &AyaHashMap<aya::maps::MapData, FlowKey, FlowPidRecord>,
        key: &FlowKey,
        stage: &str,
    ) -> Result<()> {
        let deadline = Instant::now() + EVENT_WAIT;
        while Instant::now() < deadline && map_contains(map, key)? {
            thread::sleep(Duration::from_millis(10));
        }
        if map_contains(map, key)? {
            bail!("close handling: {stage} remained present")
        }
        Ok(())
    }

    fn assert_map_owner(
        map: &AyaHashMap<aya::maps::MapData, FlowKey, FlowPidRecord>,
        key: &FlowKey,
        expected_tid: u32,
        expected_tgid: u32,
        stage: &str,
    ) -> Result<()> {
        let owner = map
            .get(key, 0)
            .with_context(|| format!("close handling: {stage} was not present"))?;
        if owner.pid != expected_tid || owner.tgid != expected_tgid {
            bail!(
                "close handling: {stage} owner was pid/tgid {}/{}, expected {expected_tid}/{expected_tgid}",
                owner.pid,
                owner.tgid
            );
        }
        Ok(())
    }

    fn assert_socket_owner(
        map: &AyaHashMap<aya::maps::MapData, u64, FlowPidRecord>,
        socket_address: u64,
        expected_tid: u32,
        expected_tgid: u32,
        stage: &str,
    ) -> Result<()> {
        let owner = map
            .get(&socket_address, 0)
            .with_context(|| format!("close handling: {stage} was not present"))?;
        if owner.pid != expected_tid || owner.tgid != expected_tgid {
            bail!(
                "close handling: {stage} owner was pid/tgid {}/{}, expected {expected_tid}/{expected_tgid}",
                owner.pid,
                owner.tgid
            );
        }
        Ok(())
    }

    fn map_contains<K: aya::Pod, V: aya::Pod>(
        map: &AyaHashMap<aya::maps::MapData, K, V>,
        key: &K,
    ) -> Result<bool> {
        match map.get(key, 0) {
            Ok(_) => Ok(true),
            Err(aya::maps::MapError::KeyNotFound) => Ok(false),
            Err(error) => Err(error).context("close handling: inspect eBPF owner map"),
        }
    }

    fn require_capability(bit: u32, name: &str) -> Result<()> {
        let status = fs::read_to_string("/proc/self/status")
            .context("attach/readiness: read /proc/self/status capabilities")?;
        let effective = status
            .lines()
            .find_map(|line| line.strip_prefix("CapEff:"))
            .map(str::trim)
            .and_then(|value| u64::from_str_radix(value, 16).ok())
            .context("attach/readiness: parse CapEff from /proc/self/status")?;
        if effective & (1_u64 << bit) == 0 {
            bail!(
                "attach/readiness prerequisite: {name} is required (CapEff bit {bit}); run //rust/netprobe:loaded_tcp_attribution_test on the designated privileged Linux worker"
            );
        }
        Ok(())
    }

    fn tcp_close_count(metrics: &Metrics) -> Result<u64> {
        let families = metrics.registry().gather();
        let mut encoded = Vec::new();
        TextEncoder::new()
            .encode(&families, &mut encoded)
            .context("close handling: encode attribution metrics")?;
        let text = String::from_utf8(encoded).context("close handling: metrics were not UTF-8")?;

        text.lines()
            .filter(|line| {
                line.starts_with("serviceradar_netprobe_attribution_records_total{")
                    && line.contains("event_kind=\"tcp_close\"")
                    && line.contains("protocol=\"tcp\"")
                    && line.contains("outcome=\"close\"")
            })
            .map(|line| {
                line.rsplit_once(' ')
                    .context("close handling: malformed close counter")?
                    .1
                    .parse::<u64>()
                    .context("close handling: parse close counter")
            })
            .try_fold(0_u64, |total, value| {
                value.map(|value| total.saturating_add(value))
            })
    }
}

fn ensure_clsact(interface: &str) -> Result<()> {
    match tc::qdisc_add_clsact(interface) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => Ok(()),
        Err(err) => Err(err).with_context(|| format!("failed to add clsact qdisc to {interface}")),
    }
}

#[cfg(test)]
mod mode_tests {
    use std::num::NonZeroU32;

    use std::collections::{HashMap, HashSet};

    use anyhow::Result;
    use aya::programs::TcAttachType;

    use std::cell::RefCell;
    use std::collections::VecDeque;
    use std::rc::Rc;

    use super::{
        DefaultRouteCarriers, DefaultRoutes, MirrorBinding, NexthopObject, TcProgramSet,
        adopt_binding_carriers, allowlist_entry_config, attach_capture_tc_programs,
        bind_mirrors_rechecking_routes, build_allowlist_entries, collect_default_route,
        collect_nexthop, default_route_carriers, default_route_ifindexes, disabled_after_fallback,
        interface_names, isolate_mirror_setup, isolate_unresolved_mirrors, netlink_align,
        observing_interface_name, parse_netlink_dump, parse_proc_net_route_defaults,
        partition_capture_interfaces, resolve_capture_interfaces, resolve_nexthop_ifindexes,
        retry_interrupted_dump,
    };

    // eBPF ABI (rust/netprobe/ebpf/src/lib.rs): INTERFACE_FLAG_TC_TAP = 1 << 0.
    const ABI_INTERFACE_FLAG_TC_TAP: u32 = 1;

    // Linux UAPI wire values (linux/rtnetlink.h, linux/nexthop.h).
    const UAPI_RTA_NH_ID: u16 = 30;
    const UAPI_RTM_NEWNEXTHOP: u16 = 104;
    const UAPI_NHA_ID: u16 = 1;
    const UAPI_NHA_GROUP: u16 = 2;
    const UAPI_NHA_OIF: u16 = 5;
    use crate::af_xdp::AfXdpInterface;

    fn parse_route_dump(stream: &[u8]) -> std::io::Result<(DefaultRoutes, bool)> {
        let mut routes = DefaultRoutes::default();
        let done = parse_netlink_dump(stream, |msg_type, payload| {
            collect_default_route(msg_type, payload, &mut routes)
        })?;
        Ok((routes, done))
    }

    fn parse_nexthop_dump(stream: &[u8]) -> HashMap<u32, NexthopObject> {
        let mut nexthops = HashMap::new();
        let done = parse_netlink_dump(stream, |msg_type, payload| {
            collect_nexthop(msg_type, payload, &mut nexthops)
        })
        .unwrap();
        assert!(done);
        nexthops
    }

    fn iface(name: &str, ifindex: u32, queues: u32) -> AfXdpInterface {
        AfXdpInterface {
            name: name.to_owned(),
            ifindex,
            queue_count: NonZeroU32::new(queues).unwrap(),
            preferred_cores: vec![None; queues as usize],
        }
    }

    #[test]
    fn lower_devices_of_a_default_route_interface_carry_the_default_route() {
        let lower = |name: &str| -> Vec<String> {
            match name {
                "vlan100" => vec!["bond0".to_owned()],
                "bond0" => vec!["eth0".to_owned(), "eth1".to_owned()],
                "eth1" => vec!["bond0".to_owned()],
                _ => Vec::new(),
            }
        };
        let carriers = default_route_carriers(["vlan100".to_owned()].into(), lower);

        for name in ["vlan100", "bond0", "eth0", "eth1"] {
            assert!(carriers.contains(name), "{name} must stay off XDP redirect");
        }
        assert!(!carriers.contains("eth-mirror1"));

        let interfaces = vec![iface("eth0", 2, 1), iface("eth-mirror1", 3, 4)];
        let (tap, af_xdp) =
            partition_capture_interfaces(&interfaces, |name| carriers.contains(name));
        assert_eq!(tap, vec![interfaces[0].clone()]);
        assert_eq!(af_xdp, vec![interfaces[1].clone()]);
    }

    #[test]
    fn partitions_default_route_and_mirror_interfaces_without_overlap() {
        let interfaces = vec![iface("eth-default0", 2, 1), iface("eth-mirror1", 3, 4)];

        let (tap, af_xdp) =
            partition_capture_interfaces(&interfaces, |name| name == "eth-default0");
        assert_eq!(tap, vec![iface("eth-default0", 2, 1)]);
        assert_eq!(af_xdp, vec![iface("eth-mirror1", 3, 4)]);

        let (tap_only, af_xdp_empty) =
            partition_capture_interfaces(&interfaces[..1], |name| name == "eth-default0");
        assert_eq!(tap_only.len(), 1);
        assert!(af_xdp_empty.is_empty());

        let (tap_empty, mirror_only) =
            partition_capture_interfaces(&interfaces[1..], |name| name == "eth-default0");
        assert!(tap_empty.is_empty());
        assert_eq!(mirror_only.len(), 1);

        let (empty_tap, empty_xdp) = partition_capture_interfaces(&[], |_| true);
        assert!(empty_tap.is_empty() && empty_xdp.is_empty());
    }

    #[test]
    fn allowlist_config_sets_tap_flag_and_preserves_it_across_budget_updates() {
        let tap = vec![iface("eth-default0", 2, 1)];
        let af_xdp = vec![iface("eth-mirror1", 3, 4)];

        let active = build_allowlist_entries(&tap, &af_xdp, true);
        assert_eq!(active.len(), 2);
        let initial_cfg = allowlist_entry_config(&active[0], 16);
        assert_eq!(initial_cfg.flags, ABI_INTERFACE_FLAG_TC_TAP);
        assert_eq!(initial_cfg.redirect_budget, 16);
        let tap_cfg = allowlist_entry_config(&active[0], 1);
        assert_eq!(tap_cfg.flags, ABI_INTERFACE_FLAG_TC_TAP);
        assert_eq!(tap_cfg.redirect_budget, 1);
        assert_eq!(tap_cfg.xsk_queue_count, 1);

        let mirror_cfg = allowlist_entry_config(&active[1], 1);
        assert_eq!(mirror_cfg.flags, 0);
        assert_eq!(mirror_cfg.redirect_budget, 1);
        assert_eq!(mirror_cfg.xsk_queue_count, 4);

        let degraded = build_allowlist_entries(&tap, &af_xdp, false);
        assert_eq!(allowlist_entry_config(&degraded[0], 16).flags, 0);
    }

    fn append_aligned(buf: &mut Vec<u8>, bytes: &[u8]) {
        buf.extend_from_slice(bytes);
        while !buf.len().is_multiple_of(4) {
            buf.push(0);
        }
    }

    fn encode_rtattr(rta_type: u16, value: &[u8]) -> Vec<u8> {
        let len = (4 + value.len()) as u16;
        let mut out = Vec::with_capacity(netlink_align(len as usize));
        out.extend_from_slice(&len.to_ne_bytes());
        out.extend_from_slice(&rta_type.to_ne_bytes());
        append_aligned(&mut out, value);
        out
    }

    fn encode_nexthop(ifindex: i32, trailing_attr: &[u8]) -> Vec<u8> {
        let len = (8 + trailing_attr.len()) as u16;
        let mut out = Vec::with_capacity(netlink_align(len as usize));
        out.extend_from_slice(&len.to_ne_bytes());
        out.push(0); // rtnh_flags
        out.push(0); // rtnh_hops
        out.extend_from_slice(&ifindex.to_ne_bytes());
        append_aligned(&mut out, trailing_attr);
        out
    }

    fn encode_nlmsg(nlmsg_type: u16, flags: u16, payload: &[u8]) -> Vec<u8> {
        let len = (16 + payload.len()) as u32;
        let mut out = Vec::with_capacity(netlink_align(len as usize));
        out.extend_from_slice(&len.to_ne_bytes());
        out.extend_from_slice(&nlmsg_type.to_ne_bytes());
        out.extend_from_slice(&flags.to_ne_bytes());
        out.extend_from_slice(&1u32.to_ne_bytes()); // seq
        out.extend_from_slice(&0u32.to_ne_bytes()); // pid
        append_aligned(&mut out, payload);
        out
    }

    fn encode_route_msg(
        family: u8,
        dst_len: u8,
        table: u8,
        rtm_type: u8,
        attrs: &[Vec<u8>],
    ) -> Vec<u8> {
        let mut payload = vec![family, dst_len, 0, 0, table, 0, 0, rtm_type, 0, 0, 0, 0];
        for attr in attrs {
            payload.extend_from_slice(attr);
        }
        encode_nlmsg(nix::libc::RTM_NEWROUTE, 0, &payload)
    }

    #[test]
    fn netlink_parser_finds_ecmp_multipath_and_policy_table_default_routes() {
        let mut stream = Vec::new();
        // Main table ECMP default route across ifindexes 2 and 3 (with nested gateway attr).
        let gw_attr = encode_rtattr(nix::libc::RTA_GATEWAY, &[192, 0, 2, 1]);
        let mut multipath = encode_nexthop(2, &gw_attr);
        multipath.extend_from_slice(&encode_nexthop(3, &[]));
        stream.extend_from_slice(&encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_MAIN,
            nix::libc::RTN_UNICAST,
            &[encode_rtattr(nix::libc::RTA_MULTIPATH, &multipath)],
        ));

        // Extended policy routing table (table 1000 via RTA_TABLE) with default route on ifindex 5.
        stream.extend_from_slice(&encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_COMPAT,
            nix::libc::RTN_UNICAST,
            &[
                encode_rtattr(nix::libc::RTA_TABLE, &1000u32.to_ne_bytes()),
                encode_rtattr(nix::libc::RTA_OIF, &5u32.to_ne_bytes()),
            ],
        ));

        // Non-default route (/24) and non-unicast default route (blackhole) must be ignored.
        stream.extend_from_slice(&encode_route_msg(
            nix::libc::AF_INET as u8,
            24,
            nix::libc::RT_TABLE_MAIN,
            nix::libc::RTN_UNICAST,
            &[encode_rtattr(nix::libc::RTA_OIF, &9u32.to_ne_bytes())],
        ));
        stream.extend_from_slice(&encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_MAIN,
            nix::libc::RTN_BLACKHOLE,
            &[encode_rtattr(nix::libc::RTA_OIF, &10u32.to_ne_bytes())],
        ));

        // NLMSG_DONE terminator.
        stream.extend_from_slice(&encode_nlmsg(
            nix::libc::NLMSG_DONE as u16,
            0,
            &0i32.to_ne_bytes(),
        ));

        let (routes, done) = parse_route_dump(&stream).unwrap();
        assert!(done);
        assert_eq!(routes.ifindexes, vec![2, 3, 5]);
        assert!(routes.nexthop_ids.is_empty());
    }

    #[test]
    fn netlink_parser_rejects_failed_dump_completion_after_valid_route() {
        let mut stream = encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_MAIN,
            nix::libc::RTN_UNICAST,
            &[encode_rtattr(nix::libc::RTA_OIF, &2u32.to_ne_bytes())],
        );
        stream.extend_from_slice(&encode_nlmsg(
            nix::libc::NLMSG_DONE as u16,
            0,
            &(-nix::libc::EBUSY).to_ne_bytes(),
        ));

        let err = parse_route_dump(&stream).unwrap_err();
        assert_eq!(err.raw_os_error(), Some(nix::libc::EBUSY));
    }

    fn encode_nexthop_msg(attrs: &[Vec<u8>]) -> Vec<u8> {
        // struct nhmsg { nh_family, nh_scope, nh_protocol, resvd, nh_flags: u32 }
        let mut payload = vec![0u8; 8];
        for attr in attrs {
            payload.extend_from_slice(attr);
        }
        encode_nlmsg(UAPI_RTM_NEWNEXTHOP, 0, &payload)
    }

    fn encode_nexthop_group(ids: &[u32]) -> Vec<u8> {
        // struct nexthop_grp { id: u32, weight: u8, weight_high: u8, resvd2: u16 }
        let mut out = Vec::new();
        for id in ids {
            out.extend_from_slice(&id.to_ne_bytes());
            out.extend_from_slice(&[0, 0, 0, 0]);
        }
        out
    }

    fn nexthop_route_dump(nh_id: u32) -> Vec<u8> {
        let mut stream = encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_MAIN,
            nix::libc::RTN_UNICAST,
            &[encode_rtattr(UAPI_RTA_NH_ID, &nh_id.to_ne_bytes())],
        );
        stream.extend_from_slice(&encode_nlmsg(
            nix::libc::NLMSG_DONE as u16,
            0,
            &0i32.to_ne_bytes(),
        ));
        stream
    }

    fn done_msg() -> Vec<u8> {
        encode_nlmsg(nix::libc::NLMSG_DONE as u16, 0, &0i32.to_ne_bytes())
    }

    #[test]
    fn nexthop_object_default_route_resolves_to_its_output_interface() {
        let (routes, done) = parse_route_dump(&nexthop_route_dump(10)).unwrap();
        assert!(done);
        assert!(routes.ifindexes.is_empty());
        assert_eq!(routes.nexthop_ids, vec![10]);

        let mut nexthops = encode_nexthop_msg(&[
            encode_rtattr(UAPI_NHA_ID, &10u32.to_ne_bytes()),
            encode_rtattr(UAPI_NHA_OIF, &7u32.to_ne_bytes()),
        ]);
        nexthops.extend_from_slice(&done_msg());
        let nexthops = parse_nexthop_dump(&nexthops);

        let (resolved, status) = resolve_nexthop_ifindexes(&routes.nexthop_ids, &nexthops);
        status.unwrap();
        assert_eq!(resolved, vec![7]);
    }

    #[test]
    fn nexthop_group_default_route_resolves_every_ecmp_member() {
        let (routes, _) = parse_route_dump(&nexthop_route_dump(20)).unwrap();

        let mut stream = encode_nexthop_msg(&[
            encode_rtattr(UAPI_NHA_ID, &20u32.to_ne_bytes()),
            encode_rtattr(UAPI_NHA_GROUP, &encode_nexthop_group(&[21, 22, 20])),
        ]);
        for (id, oif) in [(21u32, 2u32), (22, 3)] {
            stream.extend_from_slice(&encode_nexthop_msg(&[
                encode_rtattr(UAPI_NHA_ID, &id.to_ne_bytes()),
                encode_rtattr(UAPI_NHA_OIF, &oif.to_ne_bytes()),
            ]));
        }
        stream.extend_from_slice(&done_msg());
        let nexthops = parse_nexthop_dump(&stream);

        let (resolved, status) = resolve_nexthop_ifindexes(&routes.nexthop_ids, &nexthops);
        status.unwrap();
        let ifindexes: HashSet<u32> = resolved.into_iter().collect();
        assert_eq!(ifindexes, HashSet::from([2, 3]));

        let (resolved, status) = resolve_nexthop_ifindexes(&[21, 99], &nexthops);
        assert_eq!(resolved, vec![2]);
        assert_eq!(status.unwrap_err().kind(), std::io::ErrorKind::NotFound);
    }

    #[test]
    fn dumps_failing_mid_stream_keep_what_was_received_before_the_failure() {
        let ebusy = encode_nlmsg(
            nix::libc::NLMSG_DONE as u16,
            0,
            &(-nix::libc::EBUSY).to_ne_bytes(),
        );

        let mut route_stream = encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_MAIN,
            nix::libc::RTN_UNICAST,
            &[encode_rtattr(UAPI_RTA_NH_ID, &10u32.to_ne_bytes())],
        );
        route_stream.extend_from_slice(&ebusy);
        let mut routes = DefaultRoutes::default();
        let route_status = parse_netlink_dump(&route_stream, |msg_type, payload| {
            collect_default_route(msg_type, payload, &mut routes)
        })
        .map(|_| ());
        assert_eq!(routes.nexthop_ids, vec![10]);

        let mut nexthop_stream = encode_nexthop_msg(&[
            encode_rtattr(UAPI_NHA_ID, &10u32.to_ne_bytes()),
            encode_rtattr(UAPI_NHA_OIF, &7u32.to_ne_bytes()),
        ]);
        nexthop_stream.extend_from_slice(&ebusy);
        let (resolved, nexthop_status) = default_route_ifindexes(routes, || {
            let mut nexthops = HashMap::new();
            let status = parse_netlink_dump(&nexthop_stream, |msg_type, payload| {
                collect_nexthop(msg_type, payload, &mut nexthops)
            })
            .map(|_| ());
            (nexthops, status)
        });

        assert_eq!(resolved, vec![7]);
        assert_eq!(
            route_status.and(nexthop_status).unwrap_err().raw_os_error(),
            Some(nix::libc::EBUSY)
        );
    }

    #[test]
    fn missing_nexthop_object_keeps_interfaces_of_resolved_objects_as_confirmed_carriers() {
        let routes = DefaultRoutes {
            ifindexes: Vec::new(),
            nexthop_ids: vec![10, 11],
        };
        let mut nexthops = HashMap::new();
        nexthops.insert(
            10,
            NexthopObject {
                oif: Some(7),
                group: Vec::new(),
            },
        );
        let (resolved, status) = default_route_ifindexes(routes, || (nexthops, Ok(())));
        assert_eq!(resolved, vec![7]);
        let status = status.unwrap_err();
        assert_eq!(status.kind(), std::io::ErrorKind::NotFound);

        let carriers = DefaultRouteCarriers::from_discovery(
            HashSet::from(["eth-policy1".to_owned()]),
            Err(status),
            HashSet::new,
            HashSet::new(),
            no_lower,
        );
        assert!(carriers.is_confirmed_carrier("eth-policy1"));
        assert!(!carriers.is_confirmed_carrier("eth-mirror1"));
        assert!(carriers.contains("eth-mirror1"));
    }

    #[test]
    fn incomplete_discovery_alone_never_permits_attribution_only_fallback() {
        let mirror_only = names(&["eth-mirror1"]);
        let incomplete = incomplete_carriers();
        assert!(incomplete.contains("eth-mirror1"));
        assert!(!incomplete.confirms_any_carrier(&mirror_only));

        let mixed = names(&["eth0", "eth-mirror1"]);
        let confirmed = known_carriers(&["eth0"]).merge(incomplete_carriers());
        assert!(confirmed.confirms_any_carrier(&mixed));
        assert!(!confirmed.confirms_any_carrier(&mirror_only));
    }

    #[test]
    fn unresolvable_nexthop_marks_discovery_incomplete_and_keeps_inline_routes() {
        let mut stream = encode_route_msg(
            nix::libc::AF_INET as u8,
            0,
            nix::libc::RT_TABLE_COMPAT,
            nix::libc::RTN_UNICAST,
            &[
                encode_rtattr(nix::libc::RTA_TABLE, &1000u32.to_ne_bytes()),
                encode_rtattr(nix::libc::RTA_OIF, &5u32.to_ne_bytes()),
            ],
        );
        stream.extend_from_slice(&nexthop_route_dump(10));
        let routes = || parse_route_dump(&stream).unwrap().0;

        let (retained, status) = default_route_ifindexes(routes(), || {
            (
                HashMap::new(),
                Err(std::io::Error::from_raw_os_error(nix::libc::EOPNOTSUPP)),
            )
        });
        assert_eq!(retained, vec![5]);
        assert_eq!(
            status.unwrap_err().raw_os_error(),
            Some(nix::libc::EOPNOTSUPP)
        );

        let (retained, status) = default_route_ifindexes(routes(), || (HashMap::new(), Ok(())));
        assert_eq!(retained, vec![5]);
        assert_eq!(status.unwrap_err().kind(), std::io::ErrorKind::NotFound);

        let mut nexthops = HashMap::new();
        nexthops.insert(
            10,
            NexthopObject {
                oif: Some(7),
                group: Vec::new(),
            },
        );
        let (mut resolved, status) = default_route_ifindexes(routes(), || (nexthops, Ok(())));
        status.unwrap();
        resolved.sort_unstable();
        assert_eq!(resolved, vec![5, 7]);
    }

    fn no_lower(_: &str) -> Vec<String> {
        Vec::new()
    }

    #[test]
    fn proc_net_route_fallback_requires_a_zero_destination_and_zero_mask() {
        let contents = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n\
eth0\t00000000\t010200C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n\
eth-half\t00000000\t010200C0\t0003\t0\t0\t0\t00000080\t0\t0\t0\n\
eth-lan\t000200C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n";

        assert_eq!(
            parse_proc_net_route_defaults(contents),
            HashSet::from(["eth0".to_owned()])
        );
    }

    fn proc_unused() -> HashSet<String> {
        panic!("/proc/net/route must only be read when netlink discovery fails")
    }

    #[test]
    fn incomplete_default_route_discovery_keeps_carriers_and_selects_tc_tap_everywhere() {
        let interfaces = vec![
            iface("eth-policy0", 2, 1),
            iface("eth-mirror1", 3, 4),
            iface("eth-mirror2", 4, 4),
        ];

        let incomplete = DefaultRouteCarriers::from_discovery(
            HashSet::from(["eth-policy0".to_owned()]),
            Err(std::io::Error::from(std::io::ErrorKind::NotFound)),
            || HashSet::from(["eth-main0".to_owned()]),
            HashSet::new(),
            no_lower,
        );
        assert!(!incomplete.complete);
        assert_eq!(
            incomplete.carriers,
            HashSet::from(["eth-policy0".to_owned(), "eth-main0".to_owned()])
        );
        let (tap, af_xdp) =
            partition_capture_interfaces(&interfaces, |name| incomplete.contains(name));
        assert_eq!(tap, interfaces);
        assert!(af_xdp.is_empty());
        assert!(
            incomplete
                .ensure_none_of(&["eth-mirror1".to_owned(), "eth-mirror2".to_owned()])
                .is_err()
        );

        let known = DefaultRouteCarriers::from_discovery(
            HashSet::from(["eth-policy0".to_owned()]),
            Ok(()),
            proc_unused,
            HashSet::new(),
            no_lower,
        );
        assert!(known.complete);
        let (tap, af_xdp) = partition_capture_interfaces(&interfaces, |name| known.contains(name));
        assert_eq!(tap, vec![interfaces[0].clone()]);
        assert_eq!(af_xdp, interfaces[1..].to_vec());
        known
            .ensure_none_of(&["eth-mirror1".to_owned(), "eth-mirror2".to_owned()])
            .unwrap();
        assert!(
            known
                .ensure_none_of(&["eth-mirror1".to_owned(), "eth-policy0".to_owned()])
                .is_err()
        );
    }

    fn known_carriers(names: &[&str]) -> DefaultRouteCarriers {
        DefaultRouteCarriers::from_discovery(
            names.iter().map(|name| (*name).to_owned()).collect(),
            Ok(()),
            proc_unused,
            HashSet::new(),
            no_lower,
        )
    }

    #[test]
    fn fresh_discovery_promotes_mirrors_to_tc_tap_instead_of_rejecting_them() {
        let interfaces = vec![
            iface("eth-policy0", 2, 1),
            iface("eth-mirror1", 3, 4),
            iface("eth-mirror2", 4, 4),
        ];
        let mirror_names = |selected: &[AfXdpInterface]| -> Vec<String> {
            selected.iter().map(|i| i.name.clone()).collect()
        };

        let added = known_carriers(&["eth-mirror1"]).merge(known_carriers(&["eth-policy0"]));
        let (tap, af_xdp) = partition_capture_interfaces(&interfaces, |name| added.contains(name));
        assert_eq!(tap, interfaces[..2].to_vec());
        assert_eq!(af_xdp, vec![interfaces[2].clone()]);
        added.ensure_none_of(&mirror_names(&af_xdp)).unwrap();

        let incomplete = DefaultRouteCarriers::from_discovery(
            HashSet::new(),
            Err(std::io::Error::from(std::io::ErrorKind::Interrupted)),
            HashSet::new,
            HashSet::new(),
            no_lower,
        )
        .merge(known_carriers(&["eth-policy0"]));
        let (tap, af_xdp) =
            partition_capture_interfaces(&interfaces, |name| incomplete.contains(name));
        assert_eq!(tap, interfaces);
        assert!(af_xdp.is_empty());
        incomplete.ensure_none_of(&mirror_names(&af_xdp)).unwrap();
    }

    struct FakeConsumers {
        interfaces: Vec<String>,
        shut_down: Rc<RefCell<Vec<Vec<String>>>>,
    }

    impl Drop for FakeConsumers {
        fn drop(&mut self) {
            self.shut_down.borrow_mut().push(self.interfaces.clone());
        }
    }

    fn incomplete_carriers() -> DefaultRouteCarriers {
        DefaultRouteCarriers::from_discovery(
            HashSet::new(),
            Err(std::io::Error::from(std::io::ErrorKind::Interrupted)),
            HashSet::new,
            HashSet::new(),
            no_lower,
        )
    }

    #[test]
    fn default_route_appearing_after_bind_promotes_mirror_to_tc_tap() {
        let candidates = vec![iface("eth-mirror1", 3, 4), iface("eth-mirror2", 4, 4)];
        let started = RefCell::new(Vec::new());
        let shut_down = Rc::new(RefCell::new(Vec::new()));
        let mut discoveries = VecDeque::from([
            known_carriers(&["eth-policy0", "eth-mirror1"]),
            known_carriers(&["eth-policy0", "eth-mirror1"]),
        ]);

        let binding = bind_mirrors_rechecking_routes(
            &candidates,
            |mirrors| {
                let names: Vec<String> = mirrors.iter().map(|i| i.name.clone()).collect();
                started.borrow_mut().push(names.clone());
                Ok(FakeConsumers {
                    interfaces: names,
                    shut_down: Rc::clone(&shut_down),
                })
            },
            || discoveries.pop_front().unwrap(),
        );

        assert_eq!(binding.promoted, vec![candidates[0].clone()]);
        assert_eq!(binding.mirrors, vec![candidates[1].clone()]);
        let (consumers, carriers) = binding.bound.unwrap().unwrap();
        assert_eq!(consumers.interfaces, vec!["eth-mirror2".to_owned()]);
        carriers
            .ensure_none_of(&["eth-mirror2".to_owned()])
            .unwrap();
        assert_eq!(
            *started.borrow(),
            vec![
                vec!["eth-mirror1".to_owned(), "eth-mirror2".to_owned()],
                vec!["eth-mirror2".to_owned()],
            ]
        );
        assert_eq!(
            *shut_down.borrow(),
            vec![vec!["eth-mirror1".to_owned(), "eth-mirror2".to_owned()]]
        );
        drop(consumers);
        assert!(discoveries.is_empty());
    }

    #[test]
    fn incomplete_discovery_after_bind_promotes_every_mirror_to_tc_tap() {
        let candidates = vec![iface("eth-mirror1", 3, 4), iface("eth-mirror2", 4, 4)];
        let shut_down = Rc::new(RefCell::new(Vec::new()));

        let binding = bind_mirrors_rechecking_routes(
            &candidates,
            |mirrors| {
                Ok(FakeConsumers {
                    interfaces: mirrors.iter().map(|i| i.name.clone()).collect(),
                    shut_down: Rc::clone(&shut_down),
                })
            },
            incomplete_carriers,
        );

        assert_eq!(binding.promoted, candidates);
        assert!(binding.mirrors.is_empty());
        assert!(matches!(binding.bound, Ok(None)));
        assert_eq!(shut_down.borrow().len(), 1);
    }

    #[test]
    fn rebind_failure_after_promotion_keeps_the_promoted_interface() {
        let candidates = vec![iface("eth-mirror1", 3, 4), iface("eth-mirror2", 4, 4)];
        let mut attempts = 0;

        let binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| {
                attempts += 1;
                anyhow::ensure!(attempts == 1, "simulated AF_XDP bind failure");
                Ok(())
            },
            || known_carriers(&["eth-mirror1"]),
        );

        assert_eq!(binding.promoted, vec![candidates[0].clone()]);
        assert_eq!(binding.mirrors, vec![candidates[1].clone()]);
        assert!(binding.bound.is_err());
    }

    #[test]
    fn unresolvable_mirror_is_isolated_only_when_a_default_route_tap_exists() {
        let names = vec!["eth0".to_owned(), "eth-mirror1".to_owned()];
        let resolve = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            match name {
                "eth0" => Ok(vec![iface("eth0", 2, 1)]),
                other => anyhow::bail!("{other} vanished"),
            }
        };

        let carriers = known_carriers(&["eth0"]);
        let (interfaces, unresolved, mirror_resolution) =
            resolve_capture_interfaces(&names, &carriers, &mut Vec::new(), resolve).unwrap();
        assert_eq!(interfaces, vec![iface("eth0", 2, 1)]);
        assert_eq!(unresolved, vec!["eth-mirror1".to_owned()]);
        let (taps, mirrors) = partition_capture_interfaces(&interfaces, |name| name == "eth0");
        assert_eq!(taps, vec![iface("eth0", 2, 1)]);
        assert!(mirrors.is_empty());
        let mut taps = taps;
        let has_carrier_tap =
            adopt_binding_carriers(&mut carriers.clone(), &mut taps, &mut no_binding());
        isolate_unresolved_mirrors(has_carrier_tap, &unresolved, mirror_resolution).unwrap();

        let mirror_only = vec!["eth-mirror1".to_owned()];
        let no_carriers = known_carriers(&[]);
        let (interfaces, unresolved, mirror_resolution) =
            resolve_capture_interfaces(&mirror_only, &no_carriers, &mut Vec::new(), resolve)
                .unwrap();
        assert!(interfaces.is_empty());
        let has_carrier_tap =
            adopt_binding_carriers(&mut no_carriers.clone(), &mut Vec::new(), &mut no_binding());
        let err = isolate_unresolved_mirrors(has_carrier_tap, &unresolved, mirror_resolution)
            .unwrap_err();
        assert!(format!("{err:#}").contains("eth-mirror1 vanished"));

        let tap_failure = resolve_capture_interfaces(
            &mirror_only,
            &known_carriers(&["eth-mirror1"]),
            &mut Vec::new(),
            resolve,
        );
        assert!(tap_failure.is_err());
    }

    #[test]
    fn unresolvable_mirror_is_isolated_during_incomplete_discovery() {
        let carriers = known_carriers(&["eth0"]).merge(incomplete_carriers());
        let names = vec!["eth0".to_owned(), "eth-mirror1".to_owned()];
        let resolve = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            match name {
                "eth0" => Ok(vec![iface("eth0", 2, 1)]),
                other => anyhow::bail!("{other} vanished"),
            }
        };

        let (interfaces, unresolved, mirror_resolution) =
            resolve_capture_interfaces(&names, &carriers, &mut Vec::new(), resolve).unwrap();
        assert_eq!(unresolved, vec!["eth-mirror1".to_owned()]);
        let (taps, mirrors) =
            partition_capture_interfaces(&interfaces, |name| carriers.contains(name));
        assert_eq!(taps, vec![iface("eth0", 2, 1)]);
        assert!(mirrors.is_empty());
        let mut taps = taps;
        let has_carrier_tap =
            adopt_binding_carriers(&mut carriers.clone(), &mut taps, &mut no_binding());
        isolate_unresolved_mirrors(has_carrier_tap, &unresolved, mirror_resolution).unwrap();

        let mirrors_only = vec!["eth-mirror1".to_owned(), "eth-mirror2".to_owned()];
        let no_confirmed = incomplete_carriers();
        let mirror2_vanished = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            match name {
                "eth-mirror1" => Ok(vec![iface("eth-mirror1", 3, 1)]),
                other => anyhow::bail!("{other} vanished"),
            }
        };
        let (interfaces, unresolved, mirror_resolution) = resolve_capture_interfaces(
            &mirrors_only,
            &no_confirmed,
            &mut Vec::new(),
            mirror2_vanished,
        )
        .unwrap();
        let (taps, _) =
            partition_capture_interfaces(&interfaces, |name| no_confirmed.contains(name));
        assert_eq!(taps, vec![iface("eth-mirror1", 3, 1)]);
        let mut taps = taps;
        let has_carrier_tap =
            adopt_binding_carriers(&mut no_confirmed.clone(), &mut taps, &mut no_binding());
        let err = isolate_unresolved_mirrors(has_carrier_tap, &unresolved, mirror_resolution)
            .unwrap_err();
        assert!(format!("{err:#}").contains("eth-mirror2 vanished"));

        let carrier_vanished = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            match name {
                "eth-mirror1" => Ok(vec![iface("eth-mirror1", 3, 1)]),
                other => anyhow::bail!("{other} vanished"),
            }
        };
        assert!(
            resolve_capture_interfaces(&names, &carriers, &mut Vec::new(), carrier_vanished)
                .is_err()
        );
    }

    #[test]
    fn census_and_mdns_observe_the_confirmed_carrier_in_mixed_mode() {
        let interfaces = vec![iface("eth0", 2, 1), iface("eth1", 3, 4)];
        assert_eq!(
            observing_interface_name(&interfaces, &known_carriers(&["eth0"])),
            "eth0"
        );
        assert_eq!(
            observing_interface_name(&interfaces, &known_carriers(&["eth1"])),
            "eth1"
        );
        assert_eq!(
            observing_interface_name(&interfaces[1..], &known_carriers(&[])),
            "eth1"
        );
        assert_eq!(
            observing_interface_name(&[], &known_carriers(&["eth0"])),
            "ebpf"
        );
    }

    #[test]
    fn census_and_mdns_follow_a_carrier_promoted_during_binding() {
        let interfaces = vec![iface("eth-a", 2, 1), iface("eth-b", 3, 1)];
        let mut carriers = known_carriers(&[]);
        let (mut taps, candidates) =
            partition_capture_interfaces(&interfaces, |name| carriers.contains(name));
        assert_eq!(observing_interface_name(&interfaces, &carriers), "eth-a");

        let mut binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { Ok(()) },
            || known_carriers(&["eth-b"]),
        );
        assert!(adopt_binding_carriers(
            &mut carriers,
            &mut taps,
            &mut binding
        ));

        assert_eq!(observing_interface_name(&interfaces, &carriers), "eth-b");
    }

    #[test]
    fn a_carrier_vanishing_before_fallback_is_missing_not_disabled() {
        let names = vec!["eth0".to_owned(), "eth-mirror1".to_owned()];
        let resolve = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            match name {
                "eth0" => Err(anyhow::Error::new(std::io::Error::from(
                    std::io::ErrorKind::NotFound,
                ))
                .context("failed to resolve ifindex for eth0")),
                _ => Ok(vec![iface("eth-mirror1", 3, 1)]),
            }
        };
        let mut vanished = Vec::new();

        let err =
            resolve_capture_interfaces(&names, &known_carriers(&["eth0"]), &mut vanished, resolve)
                .unwrap_err();

        assert!(format!("{err:#}").contains("eth0"));
        assert_eq!(vanished, vec!["eth0".to_owned()]);
        assert_eq!(
            disabled_after_fallback(&names, &vanished),
            vec!["eth-mirror1".to_owned()]
        );
    }

    #[test]
    fn only_a_vanished_interface_is_reported_as_vanished() {
        let names = vec![
            "eth0".to_owned(),
            "eth-gone".to_owned(),
            "eth-nodev".to_owned(),
            "eth-unreadable".to_owned(),
        ];
        let resolve = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            let err = match name {
                "eth0" => return Ok(vec![iface("eth0", 2, 1)]),
                "eth-gone" => std::io::Error::from(std::io::ErrorKind::NotFound),
                "eth-nodev" => std::io::Error::from_raw_os_error(nix::libc::ENODEV),
                _ => std::io::Error::from(std::io::ErrorKind::PermissionDenied),
            };
            Err(anyhow::Error::new(err).context(format!("failed to resolve ifindex for {name}")))
        };

        let mut vanished = Vec::new();
        let (interfaces, unresolved, resolution) =
            resolve_capture_interfaces(&names, &known_carriers(&["eth0"]), &mut vanished, resolve)
                .unwrap();

        assert_eq!(interfaces, vec![iface("eth0", 2, 1)]);
        assert_eq!(unresolved, names[1..].to_vec());
        assert_eq!(vanished, names[1..3].to_vec());
        assert!(resolution.is_err());
    }

    #[test]
    fn a_carrier_that_failed_resolution_never_permits_isolating_a_mirror_failure() {
        let names = vec!["eth-a".to_owned(), "eth-b".to_owned()];
        let resolve = |name: &str| -> anyhow::Result<Vec<AfXdpInterface>> {
            match name {
                "eth-b" => Ok(vec![iface("eth-b", 3, 1)]),
                other => anyhow::bail!("{other} vanished"),
            }
        };
        let startup = known_carriers(&[]);
        let (interfaces, unresolved, mirror_resolution) =
            resolve_capture_interfaces(&names, &startup, &mut Vec::new(), resolve).unwrap();
        assert_eq!(unresolved, vec!["eth-a".to_owned()]);
        let (taps, candidates) =
            partition_capture_interfaces(&interfaces, |name| startup.contains(name));
        assert!(taps.is_empty());

        let mut discoveries = VecDeque::from([known_carriers(&["eth-a"])]);
        let mut binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { anyhow::bail!("XDP attach failed on eth-b") },
            || discoveries.pop_front().unwrap(),
        );
        let mut carriers = startup;
        let mut taps = taps;
        let has_carrier_tap = adopt_binding_carriers(&mut carriers, &mut taps, &mut binding);
        assert!(carriers.is_confirmed_carrier("eth-a"));
        assert!(!has_carrier_tap);

        let err = isolate_unresolved_mirrors(has_carrier_tap, &unresolved, mirror_resolution)
            .unwrap_err();
        assert!(format!("{err:#}").contains("eth-a vanished"));
        let err = isolate_mirror_setup(has_carrier_tap, &interface_names(&binding.mirrors), || {
            binding.bound
        })
        .unwrap_err();
        assert!(format!("{err:#}").contains("XDP attach failed on eth-b"));
    }

    #[test]
    fn an_interrupted_dump_whose_retry_fails_keeps_both_attempts() {
        let mut attempts = VecDeque::from([
            (
                vec![7],
                Err(std::io::Error::from(std::io::ErrorKind::Interrupted)),
            ),
            (
                vec![9],
                Err(std::io::Error::from_raw_os_error(nix::libc::EBUSY)),
            ),
        ]);
        let (ifindexes, status) = retry_interrupted_dump(|| attempts.pop_front().unwrap());
        assert_eq!(ifindexes, vec![7, 9]);
        assert_eq!(status.unwrap_err().raw_os_error(), Some(nix::libc::EBUSY));

        let mut attempts = VecDeque::from([
            (
                vec![7],
                Err(std::io::Error::from(std::io::ErrorKind::Interrupted)),
            ),
            (vec![9], Ok(())),
        ]);
        let (ifindexes, status) = retry_interrupted_dump(|| attempts.pop_front().unwrap());
        assert_eq!(ifindexes, vec![9]);
        assert!(status.is_ok());
    }

    #[test]
    fn carrier_confirmed_during_binding_survives_a_conservative_tc_failure() {
        let candidates = vec![iface("eth-mirror1", 3, 4), iface("eth-mirror2", 4, 4)];
        let mut discoveries =
            VecDeque::from([known_carriers(&["eth-mirror1"]), incomplete_carriers()]);

        let binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { Ok(()) },
            || discoveries.pop_front().unwrap(),
        );
        assert_eq!(binding.promoted, candidates);
        assert!(binding.mirrors.is_empty());

        let mut carriers = known_carriers(&["eth0"]);
        carriers.carriers.extend(binding.confirmed);
        let taps = names(&["eth0", "eth-mirror1", "eth-mirror2"]);
        let (carrier_taps, conservative_taps): (Vec<String>, Vec<String>) = taps
            .into_iter()
            .partition(|name| carriers.is_confirmed_carrier(name));
        assert_eq!(carrier_taps, names(&["eth0", "eth-mirror1"]));
        assert_eq!(conservative_taps, names(&["eth-mirror2"]));

        let mut programs = FakeTcPrograms {
            fail_attach: Some(("netprobe_tc_ingress", "eth-mirror2")),
            ..FakeTcPrograms::default()
        };
        let (conservative_active, _) =
            attach_capture_tc_programs(&mut programs, &carrier_taps, &conservative_taps, &[])
                .unwrap();
        assert!(!conservative_active);
        assert_eq!(
            programs.attached_interfaces(),
            pairs(&[
                ("netprobe_tc_egress", "eth-mirror1"),
                ("netprobe_tc_egress", "eth0"),
                ("netprobe_tc_ingress", "eth-mirror1"),
                ("netprobe_tc_ingress", "eth0"),
            ])
        );
    }

    #[test]
    fn default_route_appearing_during_failed_bind_still_promotes_to_tc_tap() {
        let candidates = vec![iface("eth-mirror1", 3, 4), iface("eth-mirror2", 4, 4)];

        let binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { anyhow::bail!("simulated AF_XDP bind failure") },
            || known_carriers(&["eth-mirror1"]),
        );
        assert_eq!(binding.promoted, vec![candidates[0].clone()]);
        assert_eq!(binding.mirrors, vec![candidates[1].clone()]);
        assert!(binding.bound.is_err());

        let binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { anyhow::bail!("simulated AF_XDP bind failure") },
            incomplete_carriers,
        );
        assert_eq!(binding.promoted, candidates);
        assert!(binding.mirrors.is_empty());
        assert!(binding.bound.is_err());
    }

    fn no_binding() -> MirrorBinding<()> {
        MirrorBinding {
            mirrors: Vec::new(),
            promoted: Vec::new(),
            confirmed: HashSet::new(),
            bound: Ok(None),
        }
    }

    #[test]
    fn mirror_only_bind_failure_with_incomplete_discovery_fails_cleanly() {
        let candidates = vec![iface("eth-mirror1", 3, 4)];
        let mut binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { anyhow::bail!("simulated AF_XDP bind failure") },
            incomplete_carriers,
        );
        let mut carriers = incomplete_carriers();
        let mut taps = Vec::new();
        let has_carrier_tap = adopt_binding_carriers(&mut carriers, &mut taps, &mut binding);
        assert_eq!(taps, candidates);
        assert!(!has_carrier_tap);
        let err = isolate_mirror_setup(has_carrier_tap, &interface_names(&binding.mirrors), || {
            binding.bound
        })
        .unwrap_err();
        assert!(format!("{err:#}").contains("simulated AF_XDP bind failure"));

        let mut binding = bind_mirrors_rechecking_routes(
            &candidates,
            |_mirrors| -> anyhow::Result<()> { anyhow::bail!("simulated AF_XDP bind failure") },
            incomplete_carriers,
        );
        let mut carriers = known_carriers(&["eth0"]).merge(incomplete_carriers());
        let mut taps = vec![iface("eth0", 2, 1)];
        let has_carrier_tap = adopt_binding_carriers(&mut carriers, &mut taps, &mut binding);
        assert!(has_carrier_tap);
        assert!(
            isolate_mirror_setup(has_carrier_tap, &interface_names(&binding.mirrors), || {
                binding.bound
            })
            .unwrap()
            .is_none()
        );
    }

    #[derive(Default)]
    struct FakeTcPrograms {
        loaded: HashSet<String>,
        load_calls: Vec<String>,
        attached: HashMap<u32, (String, String)>,
        next_link: u32,
        fail_attach: Option<(&'static str, &'static str)>,
    }

    impl TcProgramSet for FakeTcPrograms {
        type Link = u32;

        fn prepare_interface(&mut self, _interface: &str) -> Result<()> {
            Ok(())
        }

        fn load(&mut self, name: &str) -> Result<()> {
            self.load_calls.push(name.to_owned());
            // Aya refuses to load a program that already has an fd.
            if !self.loaded.insert(name.to_owned()) {
                anyhow::bail!("{name} AlreadyLoaded");
            }
            Ok(())
        }

        fn attach(
            &mut self,
            name: &str,
            interface: &str,
            _attach_type: TcAttachType,
        ) -> Result<u32> {
            anyhow::ensure!(self.loaded.contains(name), "{name} NotLoaded");
            if self.fail_attach == Some((name, interface)) {
                anyhow::bail!("simulated attach failure of {name} on {interface}");
            }
            self.next_link += 1;
            self.attached
                .insert(self.next_link, (name.to_owned(), interface.to_owned()));
            Ok(self.next_link)
        }

        fn detach(&mut self, _name: &str, link: u32) {
            self.attached.remove(&link);
        }
    }

    impl FakeTcPrograms {
        fn attached_interfaces(&self) -> Vec<(String, String)> {
            let mut out: Vec<_> = self.attached.values().cloned().collect();
            out.sort();
            out
        }
    }

    fn names(list: &[&str]) -> Vec<String> {
        list.iter().map(|name| (*name).to_owned()).collect()
    }

    fn pairs(list: &[(&str, &str)]) -> Vec<(String, String)> {
        let mut out: Vec<_> = list
            .iter()
            .map(|(a, b)| ((*a).to_owned(), (*b).to_owned()))
            .collect();
        out.sort();
        out
    }

    #[test]
    fn tc_programs_load_once_and_attach_to_tap_and_mirror_groups() {
        let mut programs = FakeTcPrograms::default();
        let (conservative_active, mirror_active) = attach_capture_tc_programs(
            &mut programs,
            &names(&["eth-default0"]),
            &[],
            &names(&["eth-mirror1"]),
        )
        .unwrap();

        assert!(conservative_active);
        assert!(mirror_active);
        assert_eq!(
            programs.load_calls,
            names(&["netprobe_tc_ingress", "netprobe_tc_egress"])
        );
        assert_eq!(
            programs.attached_interfaces(),
            pairs(&[
                ("netprobe_tc_egress", "eth-default0"),
                ("netprobe_tc_egress", "eth-mirror1"),
                ("netprobe_tc_ingress", "eth-default0"),
                ("netprobe_tc_ingress", "eth-mirror1"),
            ])
        );
    }

    #[test]
    fn mirror_tc_attach_failure_detaches_only_mirror_links_in_mixed_mode() {
        let mut programs = FakeTcPrograms {
            fail_attach: Some(("netprobe_tc_egress", "eth-mirror1")),
            ..FakeTcPrograms::default()
        };
        let (_, mirror_active) = attach_capture_tc_programs(
            &mut programs,
            &names(&["eth-default0"]),
            &[],
            &names(&["eth-mirror1"]),
        )
        .unwrap();

        assert!(!mirror_active);
        assert_eq!(
            programs.attached_interfaces(),
            pairs(&[
                ("netprobe_tc_egress", "eth-default0"),
                ("netprobe_tc_ingress", "eth-default0"),
            ])
        );

        let mut mirror_only = FakeTcPrograms {
            fail_attach: Some(("netprobe_tc_egress", "eth-mirror1")),
            ..FakeTcPrograms::default()
        };
        assert!(
            attach_capture_tc_programs(&mut mirror_only, &[], &[], &names(&["eth-mirror1"]))
                .is_err()
        );
        assert!(mirror_only.attached.is_empty());

        let mut tap_failure = FakeTcPrograms {
            fail_attach: Some(("netprobe_tc_ingress", "eth-default0")),
            ..FakeTcPrograms::default()
        };
        assert!(
            attach_capture_tc_programs(
                &mut tap_failure,
                &names(&["eth-default0"]),
                &[],
                &names(&["eth-mirror1"]),
            )
            .is_err()
        );
    }

    #[test]
    fn conservative_tc_attach_failure_is_isolated_only_behind_a_confirmed_carrier() {
        let mut programs = FakeTcPrograms {
            fail_attach: Some(("netprobe_tc_egress", "eth-mirror1")),
            ..FakeTcPrograms::default()
        };
        let (conservative_active, mirror_active) = attach_capture_tc_programs(
            &mut programs,
            &names(&["eth-default0"]),
            &names(&["eth-mirror1"]),
            &names(&["eth-mirror2"]),
        )
        .unwrap();

        assert!(!conservative_active);
        assert!(mirror_active);
        assert_eq!(
            programs.attached_interfaces(),
            pairs(&[
                ("netprobe_tc_egress", "eth-default0"),
                ("netprobe_tc_egress", "eth-mirror2"),
                ("netprobe_tc_ingress", "eth-default0"),
                ("netprobe_tc_ingress", "eth-mirror2"),
            ])
        );

        let mut no_carrier = FakeTcPrograms {
            fail_attach: Some(("netprobe_tc_egress", "eth-mirror1")),
            ..FakeTcPrograms::default()
        };
        assert!(
            attach_capture_tc_programs(&mut no_carrier, &[], &names(&["eth-mirror1"]), &[])
                .is_err()
        );
    }

    #[test]
    fn netlink_parser_rejects_error_and_truncated_frames() {
        let err_msg = encode_nlmsg(
            nix::libc::NLMSG_ERROR as u16,
            0,
            &(-nix::libc::EACCES).to_ne_bytes(),
        );
        let err = parse_route_dump(&err_msg).unwrap_err();
        assert_eq!(err.raw_os_error(), Some(nix::libc::EACCES));

        let truncated = vec![20u8, 0, 0, 0, 24, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0];
        assert!(parse_route_dump(&truncated).is_err());
    }

    #[test]
    fn mixed_mode_isolates_mirror_failure_while_mirror_only_fails() {
        let mirror_names = vec!["eth-mirror1".to_owned()];

        let degraded: Option<u32> = isolate_mirror_setup(true, &mirror_names, || {
            anyhow::bail!("simulated XDP attach failure")
        })
        .expect("mixed mode must keep default-route TC tap running");
        assert_eq!(degraded, None);

        let fatal: anyhow::Result<Option<u32>> = isolate_mirror_setup(false, &mirror_names, || {
            anyhow::bail!("simulated XDP attach failure")
        });
        assert!(
            fatal.is_err(),
            "mirror-only mode must still fail on XDP error"
        );

        let ok = isolate_mirror_setup(true, &mirror_names, || Ok(42u32)).unwrap();
        assert_eq!(ok, Some(42));
    }
}

mod config;
mod error;
pub mod flowpb;
mod host_slice;
mod ipfix_tls;
mod listener;
mod metrics;
mod netflow;
mod publisher;
mod sflow;
#[cfg(test)]
mod test_packets;

use anyhow::Result;
use clap::Parser;
use config::{Config, ListenerConfig};
use host_slice::HostSliceRouter;
use ipfix_tls::IpfixTlsListener;
use listener::{FlowOutput, Listener, build_handler};
use metrics::{
    HostSliceMetricsRegistry, ListenerMetrics, MetricsReporter, SubjectDropRegistry,
    run_prometheus_server,
};
use publisher::{OutboundFlow, Publisher, ready_marker_path};
use std::sync::Arc;
use std::sync::Once;
use std::time::{Duration, Instant};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

#[derive(Parser, Debug)]
#[command(author, version, about, long_about = None)]
struct Args {
    /// Path to configuration file
    #[arg(short, long, default_value = "flow-collector.json")]
    config: String,

    /// Ensure the JetStream stream (including any pending events->flows
    /// cutover) and exit. Used by the Helm bootstrap Job; no listeners are
    /// started and no UDP ports are bound.
    #[arg(long, default_value_t = false)]
    bootstrap_stream: bool,

    /// Check that the publisher readiness marker file exists and exit 0 (ready)
    /// or 1 (not ready). Used by Kubernetes readinessProbe on distroless images.
    #[arg(long, default_value_t = false)]
    check_ready: bool,

    /// Check that a non-zombie flow-collector process (other than this probe) is
    /// running in /proc and exit 0 (alive) or 1 (not running). Used by Kubernetes
    /// livenessProbe on distroless images without invoking a shell or pgrep.
    #[arg(long, default_value_t = false)]
    check_live: bool,
}

#[tokio::main]
async fn main() -> Result<()> {
    ensure_rustls_provider_installed();
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info")).init();

    let args = Args::parse();

    if args.check_ready {
        let marker = probe_ready_marker_path(&args.config);
        if marker.is_file() {
            return Ok(());
        }
        anyhow::bail!("readiness marker not found: {}", marker.display());
    }

    if args.check_live {
        if has_live_collector_process(std::path::Path::new("/proc"), std::process::id()) {
            return Ok(());
        }
        anyhow::bail!("no live serviceradar-flow-collector process found in /proc");
    }

    log::info!("Starting ServiceRadar Flow Collector");
    log::info!("Loading configuration from: {}", args.config);

    let config = Arc::new(Config::from_file(&args.config)?);

    log::info!("Configuration loaded successfully");
    log::info!("  NATS URL: {}", config.nats_url);
    log::info!("  Stream name: {}", config.stream_name);
    log::info!("  Default channel size: {}", config.channel_size);
    log::info!("  Batch size: {}", config.batch_size);
    log::info!("  Backpressure policy: DropNewest (tokio mpsc::try_send; see config.rs comment)");
    log::info!("  Listeners: {}", config.listeners.len());

    for (i, listener_cfg) in config.listeners.iter().enumerate() {
        log::info!(
            "  Listener[{}]: protocol={}, addr={}, subject={}, channel_size={}",
            i,
            listener_cfg.protocol_name(),
            listener_cfg.listen_addr(),
            listener_cfg.subject(),
            listener_cfg.channel_size(config.channel_size)
        );
    }

    if args.bootstrap_stream {
        log::info!("Running in bootstrap-stream mode (no listeners will start)");
        Publisher::bootstrap_stream(Arc::clone(&config)).await?;
        log::info!("Bootstrap finished; exiting");
        return Ok(());
    }

    let host_slice_router = Arc::new(HostSliceRouter::from_config(&config));
    let host_slice_metrics = Arc::new(HostSliceMetricsRegistry::new(
        HostSliceRouter::metric_slices(&config),
    ));
    let subject_drops = Arc::new(SubjectDropRegistry::new());

    // Publisher fan-in: each listener owns a bounded per-listener mpsc and the
    // publisher consumes from a single merged channel. This isolates noisy
    // listeners from quiet ones — a saturated sflow stream no longer steals
    // capacity from a sparse netflow stream.
    let (publisher_tx, publisher_rx) = mpsc::channel::<OutboundFlow>(config.channel_size);

    // Spawn publisher
    let publisher_config = Arc::clone(&config);
    let publisher = Publisher::new(
        publisher_config,
        publisher_rx,
        Arc::clone(&host_slice_metrics),
    );
    let publisher_handle = tokio::spawn(async move { publisher.run().await });

    // Spawn listeners
    let mut listener_handles: Vec<JoinHandle<()>> = Vec::new();
    let mut all_metrics: Vec<Arc<ListenerMetrics>> = Vec::new();
    let mut _forwarder_handles: Vec<JoinHandle<()>> = Vec::new();

    for listener_cfg in &config.listeners {
        let metrics = Arc::new(ListenerMetrics::new(
            listener_cfg.protocol_name(),
            listener_cfg.listen_addr().to_string(),
        ));
        all_metrics.push(Arc::clone(&metrics));

        // Per-listener bounded channel. Capacity defaults to the global
        // `channel_size` but can be overridden per listener so operators can
        // give sflow more headroom than netflow (or vice versa).
        let cap = listener_cfg.channel_size(config.channel_size);
        let (listener_tx, mut listener_rx) = mpsc::channel::<OutboundFlow>(cap);

        // Forwarder: drains this listener's channel into the shared publisher
        // channel. We use `send().await` here (not `try_send`) — by the time
        // a message reaches this point the listener has already accepted it,
        // so applying backpressure between the forwarder and the publisher
        // is correct (it pushes the queue depth back into the listener's
        // own channel, where drops are accounted per-subject).
        let publisher_tx_for_listener = publisher_tx.clone();
        let protocol_for_forwarder = listener_cfg.protocol_name().to_string();
        let addr_for_forwarder = listener_cfg.listen_addr().to_string();
        _forwarder_handles.push(tokio::spawn(async move {
            while let Some(msg) = listener_rx.recv().await {
                if publisher_tx_for_listener.send(msg).await.is_err() {
                    log::warn!(
                        "[{}@{}] Publisher channel closed; forwarder stopping",
                        protocol_for_forwarder,
                        addr_for_forwarder
                    );
                    break;
                }
            }
        }));

        let protocol = listener_cfg.protocol_name().to_string();
        let addr = listener_cfg.listen_addr().to_string();
        if let ListenerConfig::IpfixTls { tls, .. } = listener_cfg {
            let output = FlowOutput::new(
                listener_cfg.subject().to_string(),
                Arc::clone(&host_slice_router),
                listener_tx,
                metrics,
                Arc::clone(&subject_drops),
            );
            let listener =
                IpfixTlsListener::bind(listener_cfg.listen_addr(), tls.clone(), output).await?;
            listener_handles.push(tokio::spawn(async move {
                if let Err(e) = listener.run().await {
                    log::error!("[{}@{}] Listener error: {}", protocol, addr, e);
                }
            }));
        } else {
            let handler = build_handler(listener_cfg, Arc::clone(&metrics));
            let socket = UdpSocket::bind(listener_cfg.listen_addr()).await?;
            let listener = Listener::new(
                handler,
                socket,
                listener_cfg.buffer_size(),
                listener_cfg.subject().to_string(),
                Arc::clone(&host_slice_router),
                listener_tx,
                metrics,
                Arc::clone(&subject_drops),
            );
            listener_handles.push(tokio::spawn(async move {
                if let Err(e) = listener.run().await {
                    log::error!("[{}@{}] Listener error: {}", protocol, addr, e);
                }
            }));
        }
    }

    // Drop the original publisher sender so the publisher will shut down when
    // all forwarders complete (which happens when all listeners stop or we
    // abort them on SIGTERM).
    drop(publisher_tx);

    // Spawn metrics reporter (periodic stdout log)
    let subject_drops_for_reporter = Arc::clone(&subject_drops);
    let reporter_metrics = all_metrics.clone();
    let metrics_handle = tokio::spawn(async move {
        MetricsReporter::run(
            reporter_metrics,
            host_slice_metrics,
            subject_drops_for_reporter,
        )
        .await;
    });

    // Spawn the Prometheus exposition server if metrics_addr is set.
    // Lives independently of the publisher so a scrape failure can never
    // backpressure flow ingestion. Its /readyz handler reads the same
    // marker path the publisher's mark_publisher_ready/clear_publisher_ready
    // write. The Helm readinessProbe checks that marker file directly via
    // an exec probe, so pod readiness reflects true publisher readiness
    // rather than just "the metrics HTTP server has bound its socket".
    if let Some(addr) = config.metrics_addr.clone() {
        let prom_metrics = all_metrics.clone();
        let ready_path = ready_marker_path(&config);
        tokio::spawn(async move {
            if let Err(e) = run_prometheus_server(addr, prom_metrics, ready_path).await {
                log::error!("Prometheus metrics server error: {}", e);
            }
        });
    }

    log::info!("Flow collector started successfully");

    // Wait for publisher, or SIGTERM/SIGINT for a graceful drain of the retry
    // queue (Kubernetes termination must enter this path — not only SIGKILL).
    // Use &mut on the JoinHandle so a signal branch does NOT drop/abort the
    // publisher task (dropping a JoinHandle aborts it and skips the drain).
    let mut publisher_handle = publisher_handle;
    let mut draining = false;
    tokio::select! {
        result = &mut publisher_handle => {
            match result {
                Ok(Ok(())) => log::info!("Publisher task completed"),
                Ok(Err(e)) => log::error!("Publisher task failed: {}", e),
                Err(e) => log::error!("Publisher task panicked: {}", e),
            }
        }
        _ = metrics_handle => {
            log::info!("Metrics reporter task completed");
        }
        _ = shutdown_signal() => {
            log::info!(
                "Shutdown signal received; stopping UDP listeners (not forwarders) so queued flows drain"
            );
            // Abort only listeners. Each aborted listener drops its mpsc Sender;
            // forwarders keep draining their Receivers, then drop publisher Senders.
            for handle in listener_handles {
                handle.abort();
            }
            draining = true;
        }
    }

    if draining {
        // One absolute deadline from signal receipt for forwarder + publisher drain.
        let grace_secs: u64 = std::env::var("TERMINATION_GRACE_PERIOD_SECONDS")
            .ok()
            .and_then(|s| s.parse().ok())
            .unwrap_or(45)
            .max(1);
        // Leave a small teardown margin; never invent a floor above configured grace.
        let budget_secs = grace_secs.saturating_sub(2).max(1);
        let deadline = Instant::now() + Duration::from_secs(budget_secs);
        log::info!(
            "Drain deadline {:?} from now (grace={}s, budget={}s)",
            deadline.saturating_duration_since(Instant::now()),
            grace_secs,
            budget_secs
        );

        for handle in _forwarder_handles {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                log::warn!("Drain deadline hit while awaiting forwarders");
                break;
            }
            match tokio::time::timeout(remaining, handle).await {
                Ok(_) => {}
                Err(_) => log::warn!("Forwarder drain timed out against absolute deadline"),
            }
        }

        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            log::error!("No time left for publisher drain after forwarders");
        } else {
            match tokio::time::timeout(remaining, publisher_handle).await {
                Ok(Ok(Ok(()))) => log::info!("Publisher drained and exited cleanly"),
                Ok(Ok(Err(e))) => log::error!("Publisher exited with error during drain: {}", e),
                Ok(Err(e)) => log::error!("Publisher task panicked during drain: {}", e),
                Err(_) => {
                    log::error!("Timed out waiting for publisher drain against absolute deadline")
                }
            }
        }
    }

    log::info!("Flow collector shutting down");
    Ok(())
}

async fn shutdown_signal() {
    let ctrl_c = tokio::signal::ctrl_c();
    #[cfg(unix)]
    {
        let mut sigterm =
            match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                Ok(s) => s,
                Err(err) => {
                    log::warn!("Failed to install SIGTERM handler: {}", err);
                    let _ = ctrl_c.await;
                    return;
                }
            };
        tokio::select! {
            _ = ctrl_c => {},
            _ = sigterm.recv() => {},
        }
    }
    #[cfg(not(unix))]
    {
        let _ = ctrl_c.await;
    }
}

fn ensure_rustls_provider_installed() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

fn probe_ready_marker_path(config_path: &str) -> std::path::PathBuf {
    if let Ok(path) = std::env::var("FLOW_COLLECTOR_READY_PATH")
        && !path.is_empty()
    {
        return std::path::PathBuf::from(path);
    }
    if let Ok(cfg) = Config::from_file(config_path) {
        return ready_marker_path(&cfg);
    }
    std::path::PathBuf::from("/var/lib/serviceradar/flow-collector.ready")
}

fn is_collector_cmdline(cmdline: &[u8]) -> bool {
    let args: Vec<&[u8]> = cmdline
        .split(|&b| b == 0)
        .filter(|part| !part.is_empty())
        .collect();
    let Some(argv0) = args.first() else {
        return false;
    };
    let exe_name = argv0.rsplit(|&b| b == b'/').next().unwrap_or(argv0);
    if exe_name != b"serviceradar-flow-collector" && exe_name != b"flow-collector" {
        return false;
    }
    !args.iter().skip(1).any(|arg| {
        *arg == b"--check-live" || *arg == b"--check-ready" || *arg == b"--bootstrap-stream"
    })
}

fn is_zombie_stat(stat: &str) -> bool {
    // /proc/<pid>/stat format: "<pid> (<comm>) <state> ..."
    // Using rfind(')') handles process names containing spaces or parentheses.
    let Some(close_paren) = stat.rfind(')') else {
        return false;
    };
    stat[close_paren + 1..].trim_start().starts_with('Z')
}

fn has_live_collector_process(proc_root: &std::path::Path, self_pid: u32) -> bool {
    let Ok(entries) = std::fs::read_dir(proc_root) else {
        return false;
    };
    for entry in entries.flatten() {
        let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() else {
            continue;
        };
        if pid == self_pid {
            continue;
        }
        let pid_dir = entry.path();
        let Ok(cmdline) = std::fs::read(pid_dir.join("cmdline")) else {
            continue;
        };
        if !is_collector_cmdline(&cmdline) {
            continue;
        }
        if let Ok(stat) = std::fs::read_to_string(pid_dir.join("stat"))
            && is_zombie_stat(&stat)
        {
            continue;
        }
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Helm bootstrap Job reaches `Publisher::bootstrap_stream` (and
    /// skips every listener/UDP-socket setup below it in `main()`) only
    /// through this flag. `bootstrap_stream` itself needs a live NATS server
    /// to exercise end to end, but clap's parsing of the flag that gates it
    /// is a real, unit-testable property: if `--bootstrap-stream` were
    /// renamed, its destination field renamed out of step, or its default
    /// flipped, the Job would silently fall through to starting listeners
    /// instead of ensuring the stream and exiting.
    #[test]
    fn bootstrap_stream_flag_parses_to_true() {
        let args = Args::parse_from([
            "flow-collector",
            "--config",
            "/etc/serviceradar/flow-collector.json",
            "--bootstrap-stream",
        ]);
        assert!(args.bootstrap_stream);
    }

    #[test]
    fn bootstrap_stream_defaults_to_false_without_the_flag() {
        let args = Args::parse_from(["flow-collector", "--config", "flow-collector.json"]);
        assert!(!args.bootstrap_stream);
        assert!(!args.check_ready);
        assert!(!args.check_live);
    }

    #[test]
    fn probe_flags_parse_without_requiring_config_override() {
        let ready = Args::parse_from(["serviceradar-flow-collector", "--check-ready"]);
        assert!(ready.check_ready);
        assert!(!ready.check_live);

        let live = Args::parse_from(["serviceradar-flow-collector", "--check-live"]);
        assert!(live.check_live);
        assert!(!live.check_ready);
    }

    #[test]
    fn live_process_matcher_excludes_self_probes_and_zombies() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("system clock")
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "flow-collector-probe-test-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&root).expect("create temp proc root");

        // Self PID should be ignored.
        let self_dir = root.join("42");
        std::fs::create_dir_all(&self_dir).unwrap();
        std::fs::write(
            self_dir.join("cmdline"),
            b"/usr/local/bin/serviceradar-flow-collector\0--config\0/etc/serviceradar/flow-collector.json\0",
        )
        .unwrap();
        assert!(!has_live_collector_process(&root, 42));

        // Probe invocation should be ignored.
        let probe_dir = root.join("99");
        std::fs::create_dir_all(&probe_dir).unwrap();
        std::fs::write(
            probe_dir.join("cmdline"),
            b"/usr/local/bin/serviceradar-flow-collector\0--check-live\0",
        )
        .unwrap();
        assert!(!has_live_collector_process(&root, 42));

        // Zombie collector should be ignored.
        let zombie_dir = root.join("100");
        std::fs::create_dir_all(&zombie_dir).unwrap();
        std::fs::write(
            zombie_dir.join("cmdline"),
            b"/usr/local/bin/serviceradar-flow-collector\0--config\0/etc/serviceradar/flow-collector.json\0",
        )
        .unwrap();
        std::fs::write(zombie_dir.join("stat"), "100 (serviceradar-fl) Z 1 1 1").unwrap();
        assert!(!has_live_collector_process(&root, 42));

        // Running collector should match.
        let live_dir = root.join("101");
        std::fs::create_dir_all(&live_dir).unwrap();
        std::fs::write(
            live_dir.join("cmdline"),
            b"/usr/local/bin/serviceradar-flow-collector\0--config\0/etc/serviceradar/flow-collector.json\0",
        )
        .unwrap();
        std::fs::write(live_dir.join("stat"), "101 (serviceradar-fl) S 1 1 1").unwrap();
        assert!(has_live_collector_process(&root, 42));

        let _ = std::fs::remove_dir_all(&root);
    }
}

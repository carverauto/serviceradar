use std::sync::Arc;

use anyhow::Result;
use clap::Parser;
use serviceradar_flow_collector::{
    Config, Publisher, ensure_rustls_provider_installed, ready_marker_path, run_with_shutdown,
};
use tokio::sync::watch;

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
        let cfg = Config::from_file(&args.config).ok();
        let marker = ready_marker_path(cfg.as_ref());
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

    let config = Config::from_file(&args.config)?;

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
        Publisher::bootstrap_stream(Arc::new(config)).await?;
        log::info!("Bootstrap finished; exiting");
        return Ok(());
    }

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        shutdown_signal().await;
        let _ = shutdown_tx.send(true);
    });

    let _ = run_with_shutdown(config, shutdown_rx).await;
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

//! Shared NATS TCP readiness wait used by Rust services migrated off shell entrypoints.

use crate::{BootstrapError, Result};
use std::env;
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

const DEFAULT_WAIT_ATTEMPTS: u32 = 30;
const DEFAULT_WAIT_INTERVAL: Duration = Duration::from_secs(2);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);

fn non_empty_env(key: &str) -> Option<String> {
    env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

/// Resolve the `host:port` TCP target to probe when `WAIT_FOR_NATS` is enabled.
pub fn resolve_nats_wait_target(
    nats_host: Option<&str>,
    nats_port: Option<&str>,
    k8s_service_host: Option<&str>,
) -> String {
    let host = nats_host
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| {
            if k8s_service_host
                .map(str::trim)
                .is_some_and(|v| !v.is_empty())
            {
                "serviceradar-nats"
            } else {
                "nats"
            }
        });
    let port = nats_port
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .unwrap_or("4222");
    format!("{host}:{port}")
}

/// Wait for NATS TCP readiness if `WAIT_FOR_NATS` is set to a non-empty value.
pub async fn wait_for_nats_if_configured() -> Result<()> {
    if non_empty_env("WAIT_FOR_NATS").is_none() {
        return Ok(());
    }
    let target = resolve_nats_wait_target(
        non_empty_env("NATS_HOST").as_deref(),
        non_empty_env("NATS_PORT").as_deref(),
        non_empty_env("KUBERNETES_SERVICE_HOST").as_deref(),
    );
    tracing::info!("Waiting for NATS service at {target}...");
    wait_for_tcp_target(&target, DEFAULT_WAIT_ATTEMPTS, DEFAULT_WAIT_INTERVAL).await?;
    tracing::info!("NATS service is ready!");
    Ok(())
}

/// Retry TCP connections against every resolved socket address of `target`.
pub async fn wait_for_tcp_target(target: &str, attempts: u32, interval: Duration) -> Result<()> {
    let mut last_err = None;
    for attempt in 1..=attempts {
        let addr = target.to_string();
        let connected = tokio::task::spawn_blocking(move || {
            let mut last_err = std::io::Error::new(
                std::io::ErrorKind::AddrNotAvailable,
                "no addresses resolved",
            );
            for candidate in addr.to_socket_addrs()? {
                match TcpStream::connect_timeout(&candidate, CONNECT_TIMEOUT) {
                    Ok(_) => return Ok(()),
                    Err(err) => last_err = err,
                }
            }
            Err(last_err)
        })
        .await
        .map_err(|err| BootstrapError::NatsWait {
            target: target.to_string(),
            message: format!("port wait task failed: {err}"),
        })?;
        match connected {
            Ok(()) => return Ok(()),
            Err(err) => {
                last_err = Some(err);
                if attempt < attempts {
                    tokio::time::sleep(interval).await;
                }
            }
        }
    }
    Err(BootstrapError::NatsWait {
        target: target.to_string(),
        message: last_err
            .map(|e| e.to_string())
            .unwrap_or_else(|| "unknown error".to_string()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn resolves_nats_wait_target_for_compose_k8s_and_overrides() {
        assert_eq!(resolve_nats_wait_target(None, None, None), "nats:4222");
        assert_eq!(
            resolve_nats_wait_target(None, None, Some("10.96.0.1")),
            "serviceradar-nats:4222"
        );
        assert_eq!(
            resolve_nats_wait_target(Some("nats.demo.svc"), Some("5222"), Some("10.96.0.1")),
            "nats.demo.svc:5222"
        );
    }

    #[tokio::test]
    async fn wait_for_tcp_target_succeeds_for_listening_port_and_fails_for_closed_port() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        wait_for_tcp_target(&addr, 2, Duration::from_millis(10))
            .await
            .unwrap();
        drop(listener);

        let err = wait_for_tcp_target(&addr, 1, Duration::from_millis(10))
            .await
            .unwrap_err();
        assert!(err.to_string().contains(&addr));
    }
}

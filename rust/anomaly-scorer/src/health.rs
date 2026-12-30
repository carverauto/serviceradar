// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Health, readiness, and cardinality/drop telemetry for `serviceradar-anomaly-scorer`,
//! plus a minimal HTTP `/healthz` and `/readyz` server using `tokio::net`.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};

use serde::Serialize;
use serviceradar_anomaly_engine::engine::CounterDropCounts;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::watch;
use tracing::{info, warn};

/// Lock-free aggregate health and capacity metrics exposed on `/healthz` and `/readyz`.
pub struct ScorerHealth {
    pub enabled: AtomicBool,
    pub ready: AtomicBool,
    pub shutting_down: AtomicBool,
    pub config_version: AtomicU64,
    pub active_blocks: AtomicUsize,
    pub active_series: AtomicUsize,
    pub active_counters: AtomicUsize,
    pub max_series: AtomicUsize,
    pub dropped_at_capacity: AtomicU64,
    pub evicted_series_total: AtomicU64,
    pub excluded_points_total: AtomicU64,
    pub scored_points_total: AtomicU64,
    pub emitted_signals_total: AtomicU64,
    pub publish_failures_total: AtomicU64,
    pub counter_rate_drop_warmup: AtomicU64,
    pub counter_rate_drop_invalid_sample: AtomicU64,
    pub counter_rate_drop_at_capacity: AtomicU64,
    pub counter_rate_drop_reset_lineage: AtomicU64,
    pub counter_rate_drop_non_monotonic_time: AtomicU64,
    pub counter_rate_drop_gap: AtomicU64,
    pub counter_rate_drop_implausible_delta: AtomicU64,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ScorerHealthReport {
    pub status: &'static str,
    pub enabled: bool,
    pub ready: bool,
    pub shutting_down: bool,
    pub config_version: u64,
    pub active_blocks: usize,
    pub active_series: usize,
    pub active_counters: usize,
    pub max_series: usize,
    pub dropped_at_capacity: u64,
    pub evicted_series_total: u64,
    pub excluded_points_total: u64,
    pub scored_points_total: u64,
    pub emitted_signals_total: u64,
    pub publish_failures_total: u64,
    pub counter_rate_drop_warmup: u64,
    pub counter_rate_drop_invalid_sample: u64,
    pub counter_rate_drop_at_capacity: u64,
    pub counter_rate_drop_reset_lineage: u64,
    pub counter_rate_drop_non_monotonic_time: u64,
    pub counter_rate_drop_gap: u64,
    pub counter_rate_drop_implausible_delta: u64,
}

impl ScorerHealth {
    pub fn new(enabled: bool, max_series: usize) -> Self {
        Self {
            enabled: AtomicBool::new(enabled),
            ready: AtomicBool::new(false),
            shutting_down: AtomicBool::new(false),
            config_version: AtomicU64::new(0),
            active_blocks: AtomicUsize::new(0),
            active_series: AtomicUsize::new(0),
            active_counters: AtomicUsize::new(0),
            max_series: AtomicUsize::new(max_series),
            dropped_at_capacity: AtomicU64::new(0),
            evicted_series_total: AtomicU64::new(0),
            excluded_points_total: AtomicU64::new(0),
            scored_points_total: AtomicU64::new(0),
            emitted_signals_total: AtomicU64::new(0),
            publish_failures_total: AtomicU64::new(0),
            counter_rate_drop_warmup: AtomicU64::new(0),
            counter_rate_drop_invalid_sample: AtomicU64::new(0),
            counter_rate_drop_at_capacity: AtomicU64::new(0),
            counter_rate_drop_reset_lineage: AtomicU64::new(0),
            counter_rate_drop_non_monotonic_time: AtomicU64::new(0),
            counter_rate_drop_gap: AtomicU64::new(0),
            counter_rate_drop_implausible_delta: AtomicU64::new(0),
        }
    }

    pub fn update_counter_drops(&self, drops: CounterDropCounts) {
        self.counter_rate_drop_warmup
            .store(drops.warmup, Ordering::Relaxed);
        self.counter_rate_drop_invalid_sample
            .store(drops.invalid_sample, Ordering::Relaxed);
        self.counter_rate_drop_at_capacity
            .store(drops.at_capacity, Ordering::Relaxed);
        self.counter_rate_drop_reset_lineage
            .store(drops.reset_lineage, Ordering::Relaxed);
        self.counter_rate_drop_non_monotonic_time
            .store(drops.non_monotonic_time, Ordering::Relaxed);
        self.counter_rate_drop_gap
            .store(drops.gap, Ordering::Relaxed);
        self.counter_rate_drop_implausible_delta
            .store(drops.implausible_delta, Ordering::Relaxed);
    }

    pub fn is_ready(&self) -> bool {
        let enabled = self.enabled.load(Ordering::Acquire);
        let ready = self.ready.load(Ordering::Acquire);
        let shutting_down = self.shutting_down.load(Ordering::Acquire);
        !shutting_down && (!enabled || ready)
    }

    pub fn report(&self) -> ScorerHealthReport {
        let enabled = self.enabled.load(Ordering::Acquire);
        let ready = self.ready.load(Ordering::Acquire);
        let shutting_down = self.shutting_down.load(Ordering::Acquire);
        let status = if shutting_down {
            "shutting_down"
        } else if !enabled {
            "disabled"
        } else if ready {
            "ready"
        } else {
            "starting"
        };

        ScorerHealthReport {
            status,
            enabled,
            ready,
            shutting_down,
            config_version: self.config_version.load(Ordering::Relaxed),
            active_blocks: self.active_blocks.load(Ordering::Relaxed),
            active_series: self.active_series.load(Ordering::Relaxed),
            active_counters: self.active_counters.load(Ordering::Relaxed),
            max_series: self.max_series.load(Ordering::Relaxed),
            dropped_at_capacity: self.dropped_at_capacity.load(Ordering::Relaxed),
            evicted_series_total: self.evicted_series_total.load(Ordering::Relaxed),
            excluded_points_total: self.excluded_points_total.load(Ordering::Relaxed),
            scored_points_total: self.scored_points_total.load(Ordering::Relaxed),
            emitted_signals_total: self.emitted_signals_total.load(Ordering::Relaxed),
            publish_failures_total: self.publish_failures_total.load(Ordering::Relaxed),
            counter_rate_drop_warmup: self.counter_rate_drop_warmup.load(Ordering::Relaxed),
            counter_rate_drop_invalid_sample: self
                .counter_rate_drop_invalid_sample
                .load(Ordering::Relaxed),
            counter_rate_drop_at_capacity: self
                .counter_rate_drop_at_capacity
                .load(Ordering::Relaxed),
            counter_rate_drop_reset_lineage: self
                .counter_rate_drop_reset_lineage
                .load(Ordering::Relaxed),
            counter_rate_drop_non_monotonic_time: self
                .counter_rate_drop_non_monotonic_time
                .load(Ordering::Relaxed),
            counter_rate_drop_gap: self.counter_rate_drop_gap.load(Ordering::Relaxed),
            counter_rate_drop_implausible_delta: self
                .counter_rate_drop_implausible_delta
                .load(Ordering::Relaxed),
        }
    }
}

/// Serves HTTP `/healthz` (always 200 unless shutting down) and `/readyz`
/// (200 when ready or intentionally disabled, 503 while starting/shutting down).
pub async fn serve_health(
    addr: &str,
    health: Arc<ScorerHealth>,
    mut shutdown: watch::Receiver<bool>,
) -> std::io::Result<()> {
    let listener = TcpListener::bind(addr).await?;
    info!(%addr, "anomaly-scorer health server listening");
    loop {
        tokio::select! {
            changed = shutdown.changed() => {
                if changed.is_err() || *shutdown.borrow() {
                    return Ok(());
                }
            }
            accepted = listener.accept() => {
                let (mut stream, _) = match accepted {
                    Ok(pair) => pair,
                    Err(err) => {
                        warn!(error = %err, "health accept error");
                        continue;
                    }
                };
                let health = Arc::clone(&health);
                tokio::spawn(async move {
                    let mut buf = [0u8; 1024];
                    let n = match tokio::time::timeout(
                        std::time::Duration::from_secs(2),
                        stream.read(&mut buf),
                    ).await {
                        Ok(Ok(n)) if n > 0 => n,
                        _ => return,
                    };
                    let req = std::str::from_utf8(&buf[..n]).unwrap_or("");
                    let path = req
                        .lines()
                        .next()
                        .and_then(|line| line.split_whitespace().nth(1))
                        .unwrap_or("/");
                    let report = health.report();
                    let (code, reason) = match path {
                        "/readyz" => {
                            if health.is_ready() {
                                (200, "OK")
                            } else {
                                (503, "Service Unavailable")
                            }
                        }
                        "/healthz" | "/" | "/metrics" => {
                            if report.shutting_down {
                                (503, "Service Unavailable")
                            } else {
                                (200, "OK")
                            }
                        }
                        _ => (404, "Not Found"),
                    };
                    let body = serde_json::to_string(&report).unwrap_or_else(|_| "{}".to_owned());
                    let resp = format!(
                        "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                });
            }
        }
    }
}

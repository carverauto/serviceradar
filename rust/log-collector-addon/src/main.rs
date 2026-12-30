// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! `serviceradar-log-collector-addon` packages the ServiceRadar unified log
//! collector as a native `agent-sidecar` add-on supervised over HashiCorp
//! `go-plugin`.
//!
//! Tracing logs are written to stderr because stdout is reserved for the
//! go-plugin handshake line.

use serviceradar_log_collector_addon::LogCollectorAddon;
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(filter)
        .with_target(true)
        .try_init();

    if let Err(err) = addon_sdk::serve(LogCollectorAddon::default()).await {
        if matches!(err, addon_sdk::ServeError::Handshake(_)) {
            eprint!("{}", addon_sdk::handshake::DIRECT_EXECUTION_MESSAGE);
        } else {
            eprintln!("serviceradar-log-collector-addon: {err}");
        }
        std::process::exit(1);
    }
}

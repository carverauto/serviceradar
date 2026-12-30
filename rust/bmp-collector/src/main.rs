// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use anyhow::Result;
use clap::Parser;
use serviceradar_bmp_collector::Config;
use std::path::{Path, PathBuf};

#[derive(Parser, Debug)]
#[command(name = "serviceradar-bmp-collector")]
#[command(about = "ServiceRadar BMP collector backed by arancini-lib")]
struct Cli {
    /// Path to BMP collector JSON config.
    #[arg(long)]
    config: PathBuf,
}

#[tokio::main]
async fn main() -> Result<()> {
    env_logger::init();

    let cli = Cli::parse();
    let cfg = Config::from_file(path_to_string(&cli.config)?)?;
    serviceradar_bmp_collector::run(cfg).await
}

fn path_to_string(path: &Path) -> Result<&str> {
    path.to_str()
        .ok_or_else(|| anyhow::anyhow!("config path contains non-UTF-8 characters"))
}

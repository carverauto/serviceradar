//! Compiles the MIB modules of a manifest into a catalog, a detail file and a report.

use clap::Parser;
use snmp_mib_compiler::process::{ProcessLimits, run, supervise};
use std::path::PathBuf;
use std::process::ExitCode;

const WORKER: &str = "--worker";

/// Compile MIB modules into the SNMP name catalog.
#[derive(Debug, Parser)]
struct Arguments {
    /// JSON file that lists the packs and their files.
    #[arg(long)]
    manifest: PathBuf,
    /// Directory for catalog.bin, detail.jsonl and report.json.
    #[arg(long)]
    output: PathBuf,
    #[command(flatten)]
    limits: ProcessLimits,
    /// Compile in this process, for the process with this number. Set by the program itself.
    #[arg(long, hide = true)]
    worker: Option<u32>,
}

fn main() -> ExitCode {
    let arguments = Arguments::parse();
    let result = if let Some(parent) = arguments.worker {
        run(
            &arguments.limits,
            parent,
            &arguments.manifest,
            &arguments.output,
        )
    } else {
        let parent = std::process::id().to_string();
        supervise(&arguments.limits, &[WORKER, &parent])
            .map_err(|message| format!("error: {message}"))
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

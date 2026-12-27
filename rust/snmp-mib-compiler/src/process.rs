//! Process limits. A crafted module can exhaust memory or the stack, which ends a Rust
//! process with a signal. The compile therefore runs in a child process that limits
//! itself before it reads anything, and the parent turns its end into a clear error.

use crate::{CompileError, CompileErrorKind, Manifest, compile};
use clap::Args;
use nix::sys::resource::{Resource, setrlimit};
use nix::sys::signal::Signal;
use std::fs;
use std::io::Read;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};

const STACK_BYTES: usize = 32 * 1024 * 1024;
const MIB: u64 = 1024 * 1024;
/// Enough for one message. The rest of what a child prints is dropped.
const MAX_MESSAGE_BYTES: u64 = 64 * 1024;

/// Limits of one compile.
#[derive(Debug, Clone, Args)]
pub struct ProcessLimits {
    /// Address space of the compile, in MiB. It holds the program and its stack too.
    #[arg(long, default_value_t = 1024, value_parser = clap::value_parser!(u64).range(64..=1 << 20))]
    memory_mib: u64,
    /// CPU time of the compile, in seconds.
    #[arg(long, default_value_t = 120, value_parser = clap::value_parser!(u64).range(1..=86_400))]
    cpu_seconds: u64,
    /// Largest output file, in MiB.
    #[arg(long, default_value_t = 512, value_parser = clap::value_parser!(u64).range(1..=4096))]
    output_mib: u64,
}

/// Runs this program again with `arguments` and waits for it.
pub fn supervise(limits: &ProcessLimits, arguments: &[&str]) -> Result<(), String> {
    let program = std::env::current_exe().map_err(|e| format!("cannot find this program: {e}"))?;
    let mut child = Command::new(program)
        .args(std::env::args_os().skip(1))
        .args(arguments)
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot start the compile: {e}"))?;

    let mut message = Vec::new();
    if let Some(mut stderr) = child.stderr.take() {
        let read = (&mut stderr)
            .take(MAX_MESSAGE_BYTES)
            .read_to_end(&mut message)
            .and_then(|_| std::io::copy(&mut stderr, &mut std::io::sink()));
        read.map_err(|e| format!("cannot read the messages of the compile: {e}"))?;
    }
    let status = child
        .wait()
        .map_err(|e| format!("cannot wait for the compile: {e}"))?;
    if status.success() {
        return Ok(());
    }
    Err(explain(limits, status, &String::from_utf8_lossy(&message)))
}

/// Why a compile process ended. `message` is what it wrote to its standard error.
fn explain(limits: &ProcessLimits, status: ExitStatus, message: &str) -> String {
    let message = message.trim();
    let signal = status
        .signal()
        .and_then(|signal| Signal::try_from(signal).ok());
    match signal {
        None => message.to_string(),
        Some(Signal::SIGXCPU) => {
            let seconds = limits.cpu_seconds;
            format!("the compile needs more than {seconds} s of CPU time")
        }
        Some(Signal::SIGKILL) => {
            "the compile was killed, the system may have run out of memory".to_string()
        }
        Some(Signal::SIGXFSZ) => output_too_large(limits),
        Some(Signal::SIGABRT) if message.contains("memory allocation of") => {
            too_little_memory(limits)
        }
        Some(Signal::SIGABRT) if message.contains("overflowed its stack") => {
            let stack = STACK_BYTES as u64 / MIB;
            format!("the compile needs more than {stack} MiB of stack")
        }
        Some(signal) => {
            let line = message.lines().next().unwrap_or("it left no message");
            format!("the compiler failed with {signal}: {line}")
        }
    }
}

fn too_little_memory(limits: &ProcessLimits) -> String {
    format!(
        "the compile needs more than {} MiB of memory",
        limits.memory_mib
    )
}

fn output_too_large(limits: &ProcessLimits) -> String {
    format!("an output file is larger than {} MiB", limits.output_mib)
}

/// Compiles in this process, after limiting it. `parent` is the number of the process
/// that waits for the result.
///
/// Writes `catalog.bin`, `detail.jsonl` and `report.json` to `output`. A file only gets
/// its name when it is complete.
pub fn run(
    limits: &ProcessLimits,
    parent: u32,
    manifest: &Path,
    output: &Path,
) -> Result<(), String> {
    end_with(parent)?;
    apply(limits)?;
    let manifest: PathBuf = manifest.to_path_buf();
    let files = std::thread::Builder::new()
        .stack_size(STACK_BYTES)
        .spawn(move || compile(&Manifest::read(&manifest)?))
        .map_err(|e| format!("cannot start the compile: {e}"))?
        .join()
        .map_err(|_| "the compiler failed, this is a bug".to_string())?
        .map_err(|error: CompileError| match error.kind() {
            CompileErrorKind::OutOfMemory => too_little_memory(limits),
            _ => error.to_string(),
        })?;

    let files = [
        ("catalog.bin", files.catalog()),
        ("detail.jsonl", files.detail()),
        ("report.json", files.report()),
    ];
    if files
        .iter()
        .any(|(_, bytes)| bytes.len() as u64 > limits.output_mib * MIB)
    {
        return Err(output_too_large(limits));
    }
    let failed = |path: &Path, e| format!("cannot write {}: {e}", path.display());
    fs::create_dir_all(output).map_err(|e| failed(output, e))?;
    for (name, bytes) in files {
        let path = output.join(name);
        let partial = output.join(format!("{name}.partial"));
        fs::write(&partial, bytes).map_err(|e| failed(&partial, e))?;
        fs::rename(&partial, &path).map_err(|e| failed(&path, e))?;
    }
    Ok(())
}

/// On Linux, ends this process when `parent` ends. Without it, a compile that nobody waits
/// for could replace the files of a later one.
fn end_with(parent: u32) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    nix::sys::prctl::set_pdeathsig(Signal::SIGKILL)
        .map_err(|e| format!("cannot follow the end of the calling program: {e}"))?;
    // It can have ended before that call.
    if std::os::unix::process::parent_id() != parent {
        return Err("the program that started the compile has ended".to_string());
    }
    Ok(())
}

fn apply(limits: &ProcessLimits) -> Result<(), String> {
    let set = |name, resource, soft, hard| {
        setrlimit(resource, soft, hard).map_err(|e| format!("cannot limit the {name}: {e}"))
    };
    let memory = limits.memory_mib * MIB;
    let output = limits.output_mib * MIB;
    set("memory", Resource::RLIMIT_AS, memory, memory)?;
    // The first limit ends the process with a signal of its own, the second kills it.
    let seconds = limits.cpu_seconds;
    set("CPU time", Resource::RLIMIT_CPU, seconds, seconds + 1)?;
    set("output size", Resource::RLIMIT_FSIZE, output, output)?;
    set("core dump", Resource::RLIMIT_CORE, 0, 0)
}

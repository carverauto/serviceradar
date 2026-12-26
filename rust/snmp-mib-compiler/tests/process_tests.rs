//! Runs the program, because only a process can have limits.

use crate::fixtures::{Collection, TANK_MIB, module_text};
use snmp_mib::Catalog;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::process::ExitStatusExt;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

/// Bazel names the program in a variable of the test, Cargo in one of the compiler.
fn program() -> PathBuf {
    std::env::var_os("SNMP_MIB_COMPILE")
        .map(PathBuf::from)
        .or_else(|| option_env!("CARGO_BIN_EXE_snmp-mib-compile").map(PathBuf::from))
        .expect("the location of snmp-mib-compile")
}

fn run(collection: &Collection, limits: &[&str]) -> Output {
    Command::new(program())
        .arg("--manifest")
        .arg(collection.manifest())
        .arg("--output")
        .arg(collection.path().join("out"))
        .args(limits)
        .output()
        .unwrap()
}

/// The program ended by itself with one line about the reason.
fn refusal(collection: &Collection, limits: &[&str]) -> String {
    let output = run(collection, limits);
    let message = String::from_utf8(output.stderr).unwrap();
    assert_eq!(output.status.code(), Some(1), "{message}");
    assert_eq!(output.status.signal(), None);
    assert_eq!(message.lines().count(), 1, "{message}");
    assert!(!collection.path().join("out/catalog.bin").exists());
    message
}

/// Many small definitions, which need far more memory than their text.
fn large_module() -> String {
    let body: String = (0..60_000)
        .map(|number| format!("x{number} OBJECT IDENTIFIER ::= {{ enterprises 99999 {number} }}\n"))
        .collect();
    module_text("ACME-MIB", &body)
}

#[test]
fn the_program_writes_the_three_files() {
    let collection = Collection::single(TANK_MIB);
    let output = run(&collection, &[]);
    assert!(output.status.success(), "{output:?}");

    let expected = collection.compile().output;
    let read = |name: &str| std::fs::read(collection.path().join("out").join(name)).unwrap();
    assert_eq!(read("catalog.bin"), expected.catalog());
    assert_eq!(read("detail.jsonl"), expected.detail());
    assert_eq!(read("report.json"), expected.report());
    assert!(Catalog::open(&collection.path().join("out/catalog.bin")).is_ok());
    let files = std::fs::read_dir(collection.path().join("out")).unwrap();
    assert_eq!(files.count(), 3);
}

#[test]
fn too_much_memory_is_a_clear_error() {
    let message = refusal(
        &Collection::single(&large_module()),
        &["--memory-mib", "64"],
    );
    assert_eq!(
        message,
        "error: the compile needs more than 64 MiB of memory\n"
    );
}

#[test]
fn too_much_cpu_time_is_a_clear_error() {
    // Many times more work than fits in one second.
    let modules: String = (0..20_000)
        .map(|number| {
            let name = format!("M{number}-MIB");
            module_text(
                &name,
                &format!("x OBJECT IDENTIFIER ::= {{ enterprises {number} }}"),
            )
        })
        .collect();
    let message = refusal(&Collection::single(&modules), &["--cpu-seconds", "1"]);
    assert_eq!(
        message,
        "error: the compile needs more than 1 s of CPU time\n"
    );
}

#[test]
fn too_much_output_is_a_clear_error() {
    let message = refusal(&Collection::single(&large_module()), &["--output-mib", "1"]);
    assert_eq!(message, "error: an output file is larger than 1 MiB\n");
}

#[test]
fn a_refused_module_is_named() {
    let types: String = (1..200)
        .map(|number| format!("Type{number} ::= Type{}\n", number + 1))
        .collect();
    let text = module_text("ACME-MIB", &types);
    let message = refusal(&Collection::single(&text), &[]);
    assert_eq!(
        message,
        "error: acme/module.mib, module ACME-MIB: the limit for type chain length is 64\n"
    );
}

/// Otherwise it would replace the files of a later compile. A shell stands in for the
/// program that waits, because it can say when the compile has been started.
#[cfg(target_os = "linux")]
#[test]
fn a_compile_ends_when_the_program_that_waits_for_it_is_killed() {
    let collection = Collection::single(&large_module());
    let mut waiting = Command::new("sh")
        .args(["-c", r#""$0" "$@" --worker $$ & echo started; wait"#])
        .arg(program())
        .arg("--manifest")
        .arg(collection.manifest())
        .arg("--output")
        .arg(collection.path().join("out"))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut output = BufReader::new(waiting.stdout.take().unwrap());
    let mut line = String::new();
    output.read_line(&mut line).unwrap();
    assert_eq!(line, "started\n");
    waiting.kill().unwrap();
    waiting.wait().unwrap();

    // The compile has the same standard output, so this waits until it has ended too.
    output.read_to_string(&mut line).unwrap();
    assert!(!collection.path().join("out/catalog.bin").exists());
}

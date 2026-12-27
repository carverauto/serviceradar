//! Runs the program, because only a process can have limits.

use crate::fixtures::{Collection, TANK_MIB, enterprise, module_text};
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

/// The resolver gets the text of each module alone, never a copy of the whole file for
/// each module.
#[test]
fn many_modules_in_one_file_fit_in_the_default_memory() {
    let comment = format!("-- {}\n", "x".repeat(96)).repeat(100);
    let text: String = (0..400)
        .map(|number| {
            let oid = format!("x{number} OBJECT IDENTIFIER ::= {{ enterprises 99999 {number} }}");
            module_text(&format!("ACME{number}-MIB"), &format!("{comment}{oid}"))
        })
        .collect();
    assert!(text.len() > 4_000_000);
    let collection = Collection::single(&text);
    let output = run(&collection, &[]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let catalog = Catalog::open(&collection.path().join("out/catalog.bin")).unwrap();
    let last = catalog.get(&enterprise(&[99999, 399])).unwrap();
    assert_eq!((last.module(), last.name()), ("ACME399-MIB", "x399"));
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

/// Reading a file asks for its memory in another way than the compile does.
#[test]
fn a_file_that_does_not_fit_in_the_memory_is_a_clear_error() {
    let file = " ".repeat(60_000_000);
    let message = refusal(&Collection::single(&file), &["--memory-mib", "64"]);
    assert_eq!(
        message,
        "error: the compile needs more than 64 MiB of memory\n"
    );
}

/// The stack alone takes 32 MiB, so a smaller limit could not even start the compile.
#[test]
fn the_smallest_memory_limit_is_enough_for_a_small_module() {
    let collection = Collection::single(TANK_MIB);
    let output = run(&collection, &["--memory-mib", "63"]);
    assert_eq!(output.status.code(), Some(2));
    let message = String::from_utf8(output.stderr).unwrap();
    assert!(message.contains("63 is not in 64.."), "{message}");

    let output = run(&collection, &["--memory-mib", "64"]);
    assert!(output.status.success(), "{output:?}");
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

/// Reading all lines that are left at each line would take minutes.
#[test]
fn a_text_with_many_comment_lines_is_read_in_time() {
    // The text can quote a clause behind the comments.
    for (line, behind) in [("--\n", ""), ("#\n", ""), ("--\n", "STATUS current\n")] {
        let text = format!(
            "x OBJECT-TYPE\nSYNTAX INTEGER\nACCESS read-only\nSTATUS mandatory\n\
             DESCRIPTION \"text\n{}{behind}\"\n::= {{ enterprises 99999 }}",
            line.repeat(200_000)
        );
        let collection = Collection::single(&module_text("ACME-MIB", &text));
        let output = run(&collection, &["--cpu-seconds", "10"]);
        assert!(output.status.success(), "{line:?} {behind:?}: {output:?}");
    }
}

#[test]
fn too_much_output_is_a_clear_error() {
    let message = refusal(&Collection::single(&large_module()), &["--output-mib", "1"]);
    assert_eq!(message, "error: an output file is larger than 1 MiB\n");
}

#[test]
fn a_refused_module_is_named() {
    let same_name: String = (0..1100)
        .map(|number| format!("x OBJECT IDENTIFIER ::= {{ enterprises {number} }}\n"))
        .collect();
    let text = module_text("ACME-MIB", &same_name);
    let message = refusal(&Collection::single(&text), &[]);
    assert_eq!(
        message,
        "error: acme/module.mib, module ACME-MIB: the limit for repeated names is 1000\n"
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

use crate::fixtures::{Collection, module_text, scalar_module};
use snmp_mib_compiler::{CompileError, CompileErrorKind};

/// The limit that stopped a compile.
fn limit(result: Result<crate::fixtures::Compiled, CompileError>) -> &'static str {
    match result.map(|_| ()).unwrap_err().kind() {
        CompileErrorKind::Limit { limit, .. } => limit,
        kind => panic!("expected a limit, found {kind:?}"),
    }
}

fn import_chain(length: usize) -> String {
    let modules = (0..length).map(|number| {
        let next = number + 1;
        format!(
            "CHAIN{number}-MIB DEFINITIONS ::= BEGIN\nIMPORTS base FROM CHAIN{next}-MIB;\n\
             x{number} OBJECT IDENTIFIER ::= {{ base {number} }}\nEND\n"
        )
    });
    let last = module_text(
        &format!("CHAIN{length}-MIB"),
        "base OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    modules.chain([last]).collect()
}

#[test]
fn a_long_import_chain_is_refused() {
    assert!(Collection::single(&import_chain(50)).try_compile().is_ok());
    let refused = Collection::single(&import_chain(300)).try_compile();
    assert_eq!(limit(refused), "import chain length");
}

/// Two modules that import from each other are common. Only the chain counts.
#[test]
fn modules_that_import_from_each_other_are_accepted() {
    let text = "A-MIB DEFINITIONS ::= BEGIN\nIMPORTS b FROM B-MIB enterprises FROM SNMPv2-SMI;\n\
        a OBJECT IDENTIFIER ::= { enterprises 99999 }\na2 OBJECT IDENTIFIER ::= { b 2 }\nEND\n\
        B-MIB DEFINITIONS ::= BEGIN\nIMPORTS a FROM A-MIB;\n\
        b OBJECT IDENTIFIER ::= { a 1 }\nEND\n";
    let compiled = Collection::single(text).compile();
    let oid = crate::fixtures::enterprise(&[99999, 1, 2]);
    assert_eq!(compiled.name(&oid), "A-MIB::a2");
}

#[test]
fn a_long_type_chain_is_refused() {
    let chain = |length: usize| {
        let types: String = (1..length)
            .map(|number| format!("Type{number} ::= Type{}\n", number + 1))
            .collect();
        module_text("ACME-MIB", &format!("{types}Type{length} ::= INTEGER"))
    };
    assert!(Collection::single(&chain(30)).try_compile().is_ok());
    let refused = Collection::single(&chain(100)).try_compile();
    assert_eq!(limit(refused), "type chain length");
}

#[test]
fn mass_duplicates_are_refused() {
    let same_name: String = (0..1100)
        .map(|number| format!("x OBJECT IDENTIFIER ::= {{ enterprises {number} }}\n"))
        .collect();
    let refused = Collection::single(&module_text("ACME-MIB", &same_name)).try_compile();
    assert_eq!(limit(refused), "repeated names");

    let same_oid: String = (0..1100)
        .map(|number| format!("x{number} OBJECT IDENTIFIER ::= {{ enterprises 1 }}\n"))
        .collect();
    let refused = Collection::single(&module_text("ACME-MIB", &same_oid)).try_compile();
    assert_eq!(limit(refused), "repeated OIDs");
}

#[test]
fn a_file_that_is_too_large_is_refused() {
    let text = " ".repeat(64 * 1024 * 1024 + 1);
    let refused = Collection::single(&text).try_compile();
    assert_eq!(limit(refused), "file size in bytes");
}

#[test]
fn a_path_outside_the_manifest_directory_is_refused() {
    let text = scalar_module("ACME-MIB", "level", 99999);
    for path in ["../module.mib", "/etc/hosts", "acme/../../module.mib"] {
        let error = Collection::single(&text)
            .with("files", serde_json::json!([{"path": path}]))
            .try_compile()
            .map(|_| ())
            .unwrap_err();
        assert!(
            matches!(error.kind(), CompileErrorKind::Manifest(reason) if reason.contains(path)),
            "{error}"
        );
    }
}

/// A version 1 trap has no OID of its own until it is resolved.
#[test]
fn mass_traps_with_one_number_are_refused() {
    let traps: String = (0..1100)
        .map(|number| format!("trap{number} TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 1\n"))
        .collect();
    let text = format!(
        "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS enterprises FROM RFC1155-SMI TRAP-TYPE FROM RFC-1215;\n\
         acme OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{traps}END\n"
    );
    let refused = Collection::single(&text).try_compile();
    assert_eq!(limit(refused), "repeated OIDs");
}

/// `RFC-1213` is an old name of RFC1213-MIB, which the resolver then reads, so the chain
/// goes on there.
#[test]
fn an_import_chain_through_an_old_module_name_counts() {
    // 256 modules in a row, the longest chain that is accepted.
    let chain = import_chain(255).replacen("CHAIN0-MIB", "RFC1213-MIB", 1);
    assert!(Collection::single(&chain).try_compile().is_ok());

    let top = "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS base FROM RFC-1213;\n\
        top OBJECT IDENTIFIER ::= { base 1 }\nEND\n";
    let refused = Collection::single(&format!("{top}{chain}")).try_compile();
    assert_eq!(limit(refused), "import chain length");
}

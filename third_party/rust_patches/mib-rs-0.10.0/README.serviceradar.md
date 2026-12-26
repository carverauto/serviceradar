# mib-rs 0.10.0

The library sources come from the published `mib-rs-0.10.0.crate` with SHA-256
`704b8ac3b57fd40ce21a0acf5491097f406ad37a682ccdc5c14394cf8119a798`, built from
source commit `0a76ed40fa564e1475129b207b75b1079d190e07`. The crate is licensed
MIT or Apache-2.0; both licence files are here. The command line tool, the tests
and the examples are left out. The root Cargo patch selects this copy for Cargo
and Bazel.

Our fixes, each covered by a test in `rust/snmp-mib-compiler/tests/mib_rs_fixes_tests.rs`, or for
trap OIDs in `compile_tests.rs`:

| Fix | File |
| --- | --- |
| Type nesting deeper than 32 levels is a parse error instead of a stack overflow. | `src/parser/mod.rs` |
| Long import chains are loaded with a worklist instead of recursion. | `src/load.rs` |
| Long definition chains are ordered with a non-recursive algorithm. | `src/graph/mod.rs` |
| Range alternatives are joined before they are multiplied, and memory is not reserved for the product. | `src/mib/resolver/types.rs` |
| An OID longer than 128 numbers is reported and dropped. | `src/mib/resolver/oids.rs` |
| A generic SMIv1 trap (enterprise `snmp`, numbers 0 to 5) gets its OID below `snmpTraps`, as RFC 3584 says. | `src/mib/resolver/oids.rs` |
| A stray mark in front of an expected token, an object clause or the imports, or inside an OID, is reported and skipped. | `src/parser/mod.rs` |
| A definition that cannot be parsed keeps its name and OID, so the definitions below it still resolve. | `src/parser/mod.rs` |
| A typing error in the imports, or a missing `;` after them, keeps the imports that were read. | `src/parser/mod.rs` |
| Imports that follow EXPORTS are read. | `src/parser/mod.rs` |
| Text between two modules of a file, a bad module header or an extra END is reported, and the modules after it are read. | `src/parser/mod.rs` |
| Module names that start with a lowercase letter are found by file sources and can be imported. | `src/scan.rs`, `src/parser/mod.rs` |

One change is not a fix: the home directory comes from the standard library, so
the `dirs` crate is not needed (`src/searchpath.rs`).

To see the changes, unpack the published crate and compare its `src` with this one.
Remove a fix when an upstream release contains it, and remove the Cargo patch when
none is left.

# mib-rs 0.10.0

The library sources come from the published `mib-rs-0.10.0.crate` with SHA-256
`704b8ac3b57fd40ce21a0acf5491097f406ad37a682ccdc5c14394cf8119a798`, built from
source commit `0a76ed40fa564e1475129b207b75b1079d190e07`. The crate is licensed
MIT or Apache-2.0; both licence files are here. The command line tool, the tests
and the examples are left out. The root Cargo patch selects this copy for Cargo
and Bazel.

Our fixes, each covered by a test in `mib_rs_fixes_tests.rs` or `mib_rs_parser_tests.rs`, or for
trap OIDs in `compile_tests.rs` and for import and type chains in `limit_tests.rs`:

| Fix | File |
| --- | --- |
| Type nesting deeper than 32 levels is a parse error instead of a stack overflow. | `src/parser/mod.rs` |
| Long import chains are loaded with a worklist instead of recursion. | `src/load.rs` |
| A symbol that modules pass on to each other is followed with an explicit stack instead of recursion. | `src/mib/resolver/imports.rs` |
| Effective size and range constraints are computed along each type chain without recursion and without a depth limit, and a circle of types gives the same result from every start. Walks up a type chain stop after as many steps as there are types instead of after 1,000. | `src/mib/resolver/types.rs`, `src/mib/typedef.rs`, `src/mib/resolver/checks.rs` |
| Long definition chains are ordered with a non-recursive algorithm. | `src/graph/mod.rs` |
| Range alternatives are intersected in one pass over the sorted, joined lists instead of pair by pair. A range or size constraint with a bound that cannot be read is dropped, and its diagnostic says why. | `src/mib/resolver/types.rs`, `src/mib/resolver/semantics.rs` |
| An OID longer than 128 numbers, also one made for an SMIv1 trap, is reported and dropped. | `src/mib/resolver/oids.rs` |
| Only the last definition with an OID of a repeated name is kept when a module is registered, so an earlier one cannot make it a circle or give it another kind. The module details are read from its MODULE-IDENTITY before that. An SMIv1 trap has no OID, so it neither drops another definition nor is dropped; it keeps its own node and binds its name only when the module has no other definition of that name with an OID, even one whose OID does not resolve, so a NOTIFICATION-TYPE or a node of the same name keeps its OID. | `src/mib/resolver/registration.rs`, `src/mib/resolver/oids.rs`, `src/mib/resolver/semantics.rs`, `src/mib/resolver/context.rs` |
| A label `name(number)` or `Module.name(number)` inside an OID binds its name only when the module has no definition of that name with an OID, so a definition whose OID does not resolve stays unresolved instead of taking the node of the label, and nothing below it resolves. A label whose name has no definition still names its node. | `src/mib/resolver/oids.rs` |
| A generic SMIv1 trap (enterprise `snmp`, numbers 0 to 5) gets its OID below `snmpTraps`, as RFC 3584 says. | `src/mib/resolver/oids.rs` |
| A stray mark in front of an expected token, an object clause or the imports, or inside an OID, is reported and skipped. | `src/parser/mod.rs` |
| A definition that cannot be parsed keeps its name and OID, so the definitions below it still resolve. | `src/parser/mod.rs` |
| A number that does not fit in an OID or a trap number fails the definition instead of becoming 0, and an enumeration or bit whose number does not fit is dropped from its list. | `src/parser/mod.rs` |
| A typing error in the imports, or a missing `;` after them, keeps the imports that were read. | `src/parser/mod.rs` |
| Imports that follow EXPORTS are read. | `src/parser/mod.rs` |
| Text between two modules of a file, a bad module header or an extra END is reported, and the modules after it are read. Imports without their `;` also end before `Name ::=`. A module header before the END of a module, also after a definition that cannot be read, ends that module with a missing END, and neither an OID, the imports, a module OID nor any other name that is not closed reads past it. Inside a definition no name is read where the next definition starts, and skipped braces stop there too, so a clause that is not closed cannot take the next definition's name or OID. | `src/parser/mod.rs`, `src/lexer/mod.rs` |
| Module names that start with a lowercase letter are found by file sources and can be imported. | `src/scan.rs`, `src/parser/mod.rs` |

Three changes are not fixes: the home directory comes from the standard library, so
the `dirs` crate is not needed (`src/searchpath.rs`); `compile` exports the
resolver's import aliases and revision dates, `base_module_import_alias` and
`normalize_timestamp`, so that the compiler follows the same rules
(`src/lib.rs`, `src/mib/resolver/`); and `Mib::oid_labels` lists every label
`name(number)` of an OID, because a node keeps only one name and the compiler ranks
all of them (`src/mib/mib.rs`, `src/mib/mod.rs`, `src/mib/resolver/oids.rs`).

The upstream unit tests `integral_overflow_retains_zero_and_following_definitions`
and `integral_overflow_recovery_respects_diagnostic_policy` in `src/parser/mod.rs`
describe the behaviour that the number fix replaces. They are not built here.

To see the changes, unpack the published crate and compare its `src` with this one.
Remove a fix when an upstream release contains it, and remove the Cargo patch when
none is left.

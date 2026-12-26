# mib-rs 0.10.0

The library sources come from the published `mib-rs-0.10.0.crate` with SHA-256
`704b8ac3b57fd40ce21a0acf5491097f406ad37a682ccdc5c14394cf8119a798`, built from
source commit `0a76ed40fa564e1475129b207b75b1079d190e07`. The crate is licensed
MIT or Apache-2.0; both licence files are here. The command line tool, the tests
and the examples are left out. The root Cargo patch selects this copy for Cargo
and Bazel.

Our fixes, covered by tests in `mib_rs_fixes_tests.rs`, `mib_rs_parser_tests.rs`, `label_tests.rs`,
`oid_step_tests.rs`, `standard_name_tests.rs`, `trap_oid_tests.rs` and `report_tests.rs`, or for trap OIDs in
`compile_tests.rs` and for import and type chains in `limit_tests.rs`.
The date that is read once has no test, because it changes only the time a compile takes:

| Fix | File |
| --- | --- |
| Type nesting deeper than 32 levels is a parse error instead of a stack overflow. | `src/parser/mod.rs` |
| Long import chains are loaded with a worklist instead of recursion. | `src/load.rs` |
| A symbol that modules pass on to each other is followed with an explicit stack instead of recursion. | `src/mib/resolver/imports.rs` |
| Effective size and range constraints are computed along each type chain without recursion and without a depth limit, and a circle of types gives the same result from every start. Walks up a type chain stop after as many steps as there are types instead of after 1,000. | `src/mib/resolver/types.rs`, `src/mib/typedef.rs`, `src/mib/resolver/checks.rs` |
| Long definition chains are ordered with a non-recursive algorithm. | `src/graph/mod.rs` |
| Range alternatives are intersected in one pass over the sorted, joined lists instead of pair by pair. A range or size constraint with a bound that cannot be read is dropped, and its diagnostic says why. | `src/mib/resolver/types.rs`, `src/mib/resolver/semantics.rs` |
| An OID longer than 128 numbers, also one made for an SMIv1 trap, is reported and dropped. | `src/mib/resolver/oid_steps.rs`, `src/mib/resolver/oids.rs` |
| Only the last definition with an OID of a repeated name is kept when a module is registered, so an earlier one cannot make it a circle or give it another kind. One whose OID cannot be read counts only when no other one can be read. The module details are read from its MODULE-IDENTITY before that. An SMIv1 trap has no OID, so it neither drops another definition nor is dropped; it keeps its own node and binds its name only when the module has no other definition of that name with an OID, even one whose OID does not resolve, so a NOTIFICATION-TYPE or a node of the same name keeps its OID. | `src/mib/resolver/registration.rs`, `src/mib/resolver/oids.rs`, `src/mib/resolver/semantics.rs`, `src/mib/resolver/context.rs` |
| Each step of an OID gets its node by one rule that does not depend on the order of the text or of the modules. A step after the first with a number is that child of the step before it, and its name is only a label. A step with only a name is the standard node (SNMPv2-SMI, RFC1155-SMI) when that is a child of the step before it. Otherwise a name means the first of: a definition of the module, one that it imports, a standard name (a definition of SNMPv2-SMI or RFC1155-SMI, or else a label there), a label of the module (the first in the text counts). When the one it means has no OID, the step has none either; nothing else is tried. The standard modules get their OIDs first, without the help of other modules. | `src/mib/resolver/oid_steps.rs`, `src/mib/resolver/oids.rs` |
| A first step `name(number)` goes by its name. Its number is used only for a root (0 to 2) whose name is not a definition, an import or a standard name. A name after another step has to lead to a node below it. | `src/mib/resolver/oid_steps.rs` |
| The roots `iso`, `ccitt` and `joint-iso-ccitt` are names of SNMPv2-SMI, so they can be imported from it. | `src/mib/resolver/oid_steps.rs`, `src/mib/resolver/registration.rs` |
| A definition waits only for the steps of another definition that it needs, so two definitions can use each other's labels. Only a real circle is reported as one. | `src/mib/resolver/oid_steps.rs` |
| A label names its node unless its name is a definition that the module has, imports or qualifies, also when that is a trap or its OID does not resolve. A label with the name of a trap or of a failed import cannot be used by other definitions, and `Module.name(number)` is a label only of that module. | `src/mib/resolver/oid_steps.rs`, `src/mib/resolver/oids.rs` |
| The enterprise of an SMIv1 trap is never another trap. It is looked up in other modules only when its own module does not define, import or write that name, and only when every module that defines the name or writes it as a label gives it the same node. A definition or a label without a node, and a label that its module cannot use, count as a different one. All names are looked up in one pass. | `src/mib/resolver/oid_steps.rs`, `src/mib/resolver/oids.rs` |
| A module that defines a name means its own definition, also when that has no node, and not an import of the same name. | `src/mib/resolver/context.rs` |
| An AUGMENTS clause that names an unknown row is reported as that, not as a missing OID, because the row that has the clause can have one. | `src/mib/resolver/context.rs` |
| The LAST-UPDATED date of a module is read once instead of for every label. | `src/mib/resolver/context.rs`, `src/mib/resolver/registration.rs` |
| An object of a notification that the module neither defines nor imports is taken from another module only when all objects with that name, in all modules, have one node. A node that has the name in another way, as a label or an identifier, does not count, and an object without a node is reported as unresolved. | `src/mib/resolver/semantics.rs` |
| A generic SMIv1 trap (enterprise `snmp`, numbers 0 to 5) gets its OID below `snmpTraps`, as RFC 3584 says. | `src/mib/resolver/oids.rs` |
| A stray mark in front of an expected token, an object clause or the imports, or inside an OID, is reported and skipped. | `src/parser/mod.rs` |
| A definition that cannot be parsed keeps its name and OID, so the definitions below it still resolve. When its OID cannot be read either, it keeps its name, so nothing else gets that name, and it is reported as unresolved. | `src/parser/mod.rs`, `src/mib/resolver/oids.rs` |
| A number that does not fit in an OID or a trap number fails the definition instead of becoming 0, and an enumeration or bit whose number does not fit is dropped from its list. | `src/parser/mod.rs` |
| A typing error in the imports, or a missing `;` after them, keeps the imports that were read. | `src/parser/mod.rs` |
| Imports that follow EXPORTS are read. | `src/parser/mod.rs` |
| Text between two modules of a file, a bad module header or an extra END is reported, and the modules after it are read. Imports without their `;` also end before `Name ::=`. A module header before the END of a module, also after a definition that cannot be read, ends that module with a missing END, and neither an OID, the imports, a module OID nor any other name that is not closed reads past it. Inside a definition no name is read where the next definition starts, and skipped braces stop there too, so a clause that is not closed cannot take the next definition's name or OID. | `src/parser/mod.rs`, `src/lexer/mod.rs` |
| The END of a MACRO body is found right after a comment. | `src/lexer/mod.rs` |
| A module without an END reaches to the header of the next module or to the end of the file, also when an EXPORTS list or MACRO body never ends. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| Module names that start with a lowercase letter are found by file sources, can be imported, and can stand in front of a name in an OID. | `src/scan.rs`, `src/parser/mod.rs` |

Four changes are not fixes: `parser::names_longer_than` finds names that the compiler
refuses (`src/parser/mod.rs`); the home directory comes from the standard library, so
the `dirs` crate is not needed (`src/searchpath.rs`); `compile` exports the
resolver's import aliases and revision dates, `base_module_import_alias` and
`normalize_timestamp`, and the choice between definitions of one name,
`definitions_that_count`, so that the compiler follows the same rules
(`src/lib.rs`, `src/mib/resolver/`); and `Mib::oid_labels` lists every label
`name(number)` of an OID and the roots `iso`, `ccitt` and `joint-iso-ccitt`, because a
node keeps only one name and the compiler ranks all of them (`src/mib/mib.rs`, `src/mib/mod.rs`, `src/mib/resolver/oids.rs`).

The upstream unit tests `integral_overflow_retains_zero_and_following_definitions`
and `integral_overflow_recovery_respects_diagnostic_policy` in `src/parser/mod.rs`
describe the behaviour that the number fix replaces. They are not built here.

To see the changes, unpack the published crate and compare its `src` with this one.
Remove a fix when an upstream release contains it, and remove the Cargo patch when
none is left.

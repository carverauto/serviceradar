# mib-rs 0.10.0

The library sources come from the published `mib-rs-0.10.0.crate` with SHA-256
`704b8ac3b57fd40ce21a0acf5491097f406ad37a682ccdc5c14394cf8119a798`, built from
source commit `0a76ed40fa564e1475129b207b75b1079d190e07`. The crate is licensed
MIT or Apache-2.0; both licence files are here. The command line tool, integration tests
and examples are left out. The source retains inline unit tests, which no
Bazel target builds. The root Cargo patch selects this copy for Cargo
and Bazel.

Our fixes, covered by tests in `mib_rs_fixes_tests.rs`, `mib_rs_parser_tests.rs`,
`mib_rs_word_tests.rs`, `mib_rs_damage_tests.rs`, `mib_rs_recovery_tests.rs`,
`mib_rs_clause_tests.rs`, `label_tests.rs`,
`oid_step_tests.rs`, `standard_name_tests.rs`, `trap_oid_tests.rs`, `type_tests.rs`, `import_tests.rs`,
`object_tests.rs` and `report_tests.rs`, or for trap OIDs in
`compile_tests.rs`, for import and type chains in `limit_tests.rs` and for
comment runs in quoted text in `process_tests.rs`.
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
| A module that defines or imports a type means that type, also when it cannot be read. The type is then reported as one that cannot be used, and neither an import nor a standard type takes its place. | `src/mib/resolver/context.rs`, `src/mib/resolver/registration.rs` |
| Only the definition of a repeated type that counts says what its parent is. | `src/mib/resolver/types.rs` |
| A bit whose number is negative or too large is reported and dropped instead of becoming bit 0, also in a named list behind a type of bits. | `src/lower/mod.rs`, `src/mib/resolver/types.rs`, `src/mib/resolver/semantics.rs` |
| An old module name, such as `RFC-1213`, stands for the new one also in a chain of imports, in front of a name and in conformance clauses. An import looks for a symbol there only when the module with the written name does not have it. A symbol that is imported from several modules comes from the first import in the text that leads to it. | `src/mib/resolver/context.rs`, `src/mib/resolver/imports.rs`, `src/mib/resolver/oid_steps.rs`, `src/mib/resolver/navigation.rs` |
| A chain of imports looks at each module once, and a module that does not lead to a symbol is not searched for it again. | `src/mib/resolver/imports.rs` |
| The reason for an OID that does not resolve says whether the name is unknown, has no OID, is not below the step before it or leads back to the definition. | `src/mib/resolver/oids.rs`, `src/mib/resolver/context.rs` |
| The row or table that an object names in its OID is its parent only when it has the OID of the parent, so a label or a longer OID does not make an object a column. | `src/mib/resolver/semantics.rs` |
| In INDEX, AUGMENTS, OBJECTS and VARIABLES, a local OID definition takes precedence over an import. A local or imported identifier stands for an object in another module only when both name and OID match. A local label or trap cannot select an object or hide an import. A failed import or unresolved local definition blocks fallback. | `src/mib/resolver/semantics.rs` |
| The reason for a failed import names the module that was read when that is not the one that the text names. | `src/mib/resolver/context.rs` |
| An AUGMENTS clause that names an unknown row is reported as that, not as a missing OID, because the row that has the clause can have one. | `src/mib/resolver/context.rs` |
| The LAST-UPDATED date of a module is read once instead of for every label. | `src/mib/resolver/context.rs`, `src/mib/resolver/registration.rs` |
| When a notification or trap names an object without a local OID definition or import, all objects of that name must resolve to the same node for the reference to succeed. Unresolved references are reported. | `src/mib/resolver/semantics.rs` |
| A generic SMIv1 trap (enterprise `snmp` or `snmpTraps`, numbers 0 to 5) gets its OID below `snmpTraps`, as RFC 3584 says. Other numbers are specific to the enterprise. | `src/mib/resolver/oids.rs` |
| A stray mark (`.` `,` `;` `:`) in front of an expected token, name, type, clause or the imports, after the name of a definition, or inside an OID, is reported and skipped. A `;` or `:` between two names of a list stands for the comma. | `src/parser/mod.rs` |
| A word that starts with a digit, such as `100mbps`, is one name, not a number and a name. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| A byte order mark, form feed, vertical tab, Ctrl-Z, no-break space or other Unicode space is a blank, and so is a mark that shows nothing, such as a zero width space, except inside a word. | `src/lexer/mod.rs` |
| A mark that starts a comment in another language (`#`, `%`, `!`, `&`, `*`, `//`, `/*`), a long dash that stands for `--`, or a line drawn with `==`, `~~` or `++` hides the rest of its line, or the text to a `*/` on that line, and is reported once. It can touch the word before it, but inside a word, as in `acme#port`, it is a part of the word. Behind the last name of an OID the number can be hidden, so that OID cannot be read. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| Another unexpected character is skipped alone, not with the rest of its line. When it is part of a word, that word is no name and no number, and no part of it is used. A letter that is not ASCII is always a word. At the end of a line a mark behind a word does not cost the word. An OID with a skipped character cannot be read, because it can be what is left of a step. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| Where the name of a definition cannot be read or is missing, an unfinished definition in front of it ends, so it does not get the OID. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| Status and access words, such as `current`, and reserved ASN.1 words can be names. A definition with such a name also ends an unfinished one before it. Reserved words can be enumeration labels. | `src/syntax.rs`, `src/scan.rs`, `src/lexer/mod.rs`, `src/parser/mod.rs` |
| A definition with a name that cannot be read, such as `acme.port`, is reported and skipped, and no other definition gets its OID. | `src/parser/mod.rs` |
| `---` closes a comment also when blanks of any kind follow it at the end of the line. | `src/lexer/mod.rs` |
| An apostrophe in front of text opens no hex or binary literal: a literal of several lines has only hex digits. | `src/lexer/mod.rs` |
| A string without its closing quote, or after a quote too many, ends at the next line that starts like a clause, an OID, a definition or the header of a module. It does so only when the token after the next quote cannot follow a string, because a description can quote MIB text. A quoted word in a MACRO body ends there too. Comment lines in front of such a line are read once. | `src/lexer/mod.rs` |
| An SMIv1 trap keeps its OID when a clause between its enterprise and its number cannot be read. The enterprise can stand in braces. An enterprise of several parts is reported and gives no OID. | `src/parser/mod.rs` |
| Module-qualified names such as `Module.name` are supported in OIDs. OBJECTS, VARIABLES and ENTERPRISE require unqualified names and report a parse error for this syntax. | `src/parser/mod.rs` |
| A list in front of another clause is not the OID of a definition that cannot be read, and an OID with more steps after its closing brace on the same line cannot be read. The OID of a later definition does not take its place. | `src/parser/mod.rs` |
| A default value that cannot be read, or has no closing brace, does not cost the object its kind. | `src/parser/mod.rs` |
| A compliance can name a module with a lowercase name. | `src/parser/mod.rs` |
| A definition that cannot be parsed keeps its name and OID, so the definitions below it still resolve. When its OID cannot be read either, it keeps its name, so nothing else gets that name, and it is reported as unresolved. An SMIv1 trap or a type is kept as a definition of its own kind that cannot be read, because it has no OID that could be missing. | `src/parser/mod.rs`, `src/ast/definition.rs`, `src/ir/definition.rs`, `src/lower/mod.rs`, `src/mib/resolver/oids.rs` |
| A number that does not fit in an OID or a trap number fails the definition instead of becoming 0, and an enumeration or bit whose number does not fit is dropped from its list. | `src/parser/mod.rs` |
| A typing error in the imports costs only the clause that it is in, and a missing `;` after them costs nothing. The OID of a module in the imports is skipped, and neither the last module nor an imported name in front of a comma is the name of a definition whose name is missing. | `src/parser/mod.rs` |
| Imports are read wherever they stand in a module, also after EXPORTS, a definition or stray text. | `src/parser/mod.rs` |
| An EXPORTS list without its `;` ends before the imports, a definition or the END of the module, and is reported. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| Text between two modules of a file, a bad module header or an extra END is reported, and the modules after it are read. An END in front of a definition, type or macro does not end the module. Imports without their `;` also end before `Name ::=`. A module header before the END of a module, also after a definition that cannot be read, ends that module with a missing END, and neither an OID, the imports, a module OID nor any other name that is not closed reads past it. Inside a definition no name is read where the next definition starts, and skipped braces stop there too, so a clause that is not closed cannot take the next definition's name or OID. | `src/parser/mod.rs`, `src/lexer/mod.rs` |
| The END of a MACRO body is found right after a comment. | `src/lexer/mod.rs` |
| A module without an END reaches to the header of the next module or to the end of the file, also when an EXPORTS list or MACRO body never ends. | `src/lexer/mod.rs`, `src/parser/mod.rs` |
| Module names that start with a lowercase letter are found by file sources, can be imported, and can stand in front of a name in an OID, also when the imports come after it. | `src/scan.rs`, `src/parser/mod.rs` |

Five changes are not fixes: `parser::names_longer_than` finds names that the compiler
refuses (`src/parser/mod.rs`); the home directory comes from the standard library, so
the `dirs` crate is not needed (`src/searchpath.rs`); `compile` exports the
resolver's import aliases and revision dates, `base_module_import_alias` and
`normalize_timestamp`, and the choice between definitions of one name,
`definitions_that_count`, so that the compiler follows the same rules
(`src/lib.rs`, `src/mib/resolver/`); `Mib::replaced_symbols` lists the symbols that an
import, OID or conformance clause with an old module name takes from its replacement.
Mandatory group names keep their source ranges for this report, so the compiler can say
where another vendor supplied a symbol (`src/mib/`, `src/ir/definition.rs`, `src/lower/mod.rs`); and `Mib::oid_labels` lists every label
`name(number)` of an OID and the roots `iso`, `ccitt` and `joint-iso-ccitt`, because a
node keeps only one name and the compiler ranks all of them (`src/mib/mib.rs`, `src/mib/mod.rs`, `src/mib/resolver/oids.rs`).

The upstream unit tests of an unexpected character, `unexpected_character` and
`lossless_preserves_invalid_byte_recovery` in `src/lexer/mod.rs`,
`invalid_input_is_retained_in_an_error_node` and `traversal_is_depth_first_and_in_source_order`
in `src/cst/mod.rs`, are changed to the new rule.

The upstream unit tests `integral_overflow_retains_zero_and_following_definitions`
and `integral_overflow_recovery_respects_diagnostic_policy` in `src/parser/mod.rs`
describe the behaviour that the number fix replaces. They are not built here.

To see the changes, unpack the published crate and compare its `src` with this one.
Remove a fix when an upstream release contains it, and remove the Cargo patch when
none is left.

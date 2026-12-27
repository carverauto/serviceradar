//! Lowering pass: transforms an [`ast::Module`] into an
//! [`ir::Module`].
//!
//! Lowering normalizes SMIv1 and SMIv2 constructs into a unified IR,
//! detects the source language, flattens grouped imports into individual
//! entries, and runs validation checks (date formats, missing
//! MODULE-IDENTITY, required macro imports).

pub mod base_modules;
mod dates;

use std::collections::HashSet;

use crate::ast;
use crate::ir;
use crate::source::{SourceDocument, SourceRange};
use crate::types::{DiagCode, Diagnostic, DiagnosticConfig, Language, Status};
use tracing::{debug, debug_span, info_span};

/// Tracks state accumulated during the lowering pass: diagnostics,
/// detected language, and the source document used for diagnostics.
pub(crate) struct LoweringContext<'a> {
    pub diagnostics: Vec<Diagnostic>,
    pub language: Language,
    pub diag_config: &'a DiagnosticConfig,
    document: &'a SourceDocument,
    module_name: String,
}

impl<'a> LoweringContext<'a> {
    fn new(document: &'a SourceDocument, diag_config: &'a DiagnosticConfig) -> Self {
        LoweringContext {
            diagnostics: Vec::new(),
            language: Language::Unknown,
            diag_config,
            document,
            module_name: String::new(),
        }
    }

    /// Records a diagnostic if the current config allows it.
    pub(crate) fn emit_diagnostic(&mut self, code: DiagCode, range: SourceRange, message: String) {
        if !self.diag_config.should_collect(code) {
            return;
        }
        let severity = self.diag_config.effective_severity(code);
        self.document
            .slice(range)
            .expect("lowering range belongs to its source document");
        self.diagnostics.push(Diagnostic {
            severity,
            code,
            message,
            module: Some(self.module_name.clone()),
            range: Some(range),
        });
    }
}

/// Transforms an AST module into a normalized [`ir::Module`].
///
/// Lowering unifies SMIv1/SMIv2 constructs, flattens imports, and runs
/// validation checks. The source document provides byte slicing, source
/// identity, and diagnostic positions. The AST is not needed after this returns.
pub fn lower(
    ast_module: ast::Module,
    document: &SourceDocument,
    diag_config: &DiagnosticConfig,
) -> ir::Module {
    let module_name = ast_module
        .name
        .as_ref()
        .map(|id| id.name.clone())
        .unwrap_or_default();
    let span = info_span!(
        target: "mib_rs::lower",
        "lower",
        component = "lower",
        module = %module_name,
        import_clause_count = ast_module.imports.len(),
        definition_count = ast_module.body.len(),
        byte_count = document.bytes().len(),
        reporting = ?diag_config.reporting,
    );
    let _guard = span.enter();

    let mut ctx = LoweringContext::new(document, diag_config);

    document
        .slice(ast_module.span)
        .expect("AST module belongs to the lowering source document");
    let mut module = ir::Module::new(module_name, Some(ast_module.span));
    ctx.module_name = module.name.clone();

    run_phase("imports", || {
        module.imports = lower_imports(&ast_module.imports);
        ctx.language = detect_language(&ast_module);
        module.language = ctx.language;
        debug!(
            target: "mib_rs::lower",
            component = "lower",
            phase = "imports",
            module = %module.name,
            import_count = module.imports.len(),
            language = ?module.language,
            "phase complete",
        );
    });

    run_phase("definitions", || {
        for def in &ast_module.body {
            if let Some(lowered) = lower_definition(def, &mut ctx) {
                module.definitions.push(lowered);
            }
        }
        let counts = DefinitionCounts::from_definitions(&module.definitions);
        debug!(
            target: "mib_rs::lower",
            component = "lower",
            phase = "definitions",
            module = %module.name,
            definition_count = module.definitions.len(),
            object_type_count = counts.object_types,
            module_identity_count = counts.module_identities,
            object_identity_count = counts.object_identities,
            notification_count = counts.notifications,
            type_def_count = counts.type_defs,
            value_assignment_count = counts.value_assignments,
            object_group_count = counts.object_groups,
            notification_group_count = counts.notification_groups,
            compliance_count = counts.compliances,
            capability_count = counts.capabilities,
            "phase complete",
        );
    });

    run_phase("checks", || {
        check_module_name_suffix(&mut ctx, &module);
        check_module_identity_dates(&mut ctx, &ast_module);

        if module.language == Language::SMIv2 && !base_modules::is_base_module(&module.name) {
            check_module_identity_structure(&mut ctx, &module);
            check_macro_imports(&mut ctx, &ast_module, &module);
        }
        debug!(
            target: "mib_rs::lower",
            component = "lower",
            phase = "checks",
            module = %module.name,
            diagnostic_count = ctx.diagnostics.len(),
            "phase complete",
        );
    });

    run_phase("diagnostics", || {
        for d in &ast_module.diagnostics {
            if !ctx.diag_config.should_collect(d.code) {
                continue;
            }
            if let Some(range) = d.range {
                ctx.document
                    .slice(range)
                    .expect("parser diagnostic belongs to its source document");
            }
            module.diagnostics.push(Diagnostic {
                severity: ctx.diag_config.effective_severity(d.code),
                code: d.code,
                message: d.message.clone(),
                module: d
                    .module
                    .clone()
                    .or_else(|| (!module.name.is_empty()).then(|| module.name.clone())),
                range: d.range,
            });
        }

        module.diagnostics.extend(ctx.diagnostics);
        debug!(
            target: "mib_rs::lower",
            component = "lower",
            phase = "diagnostics",
            module = %module.name,
            diagnostic_count = module.diagnostics.len(),
            "phase complete",
        );
    });

    let counts = DefinitionCounts::from_definitions(&module.definitions);
    debug!(
        target: "mib_rs::lower",
        component = "lower",
        module = %module.name,
        language = ?module.language,
        import_count = module.imports.len(),
        definition_count = module.definitions.len(),
        diagnostic_count = module.diagnostics.len(),
        object_type_count = counts.object_types,
        module_identity_count = counts.module_identities,
        object_identity_count = counts.object_identities,
        notification_count = counts.notifications,
        type_def_count = counts.type_defs,
        value_assignment_count = counts.value_assignments,
        object_group_count = counts.object_groups,
        notification_group_count = counts.notification_groups,
        compliance_count = counts.compliances,
        capability_count = counts.capabilities,
        "lower complete",
    );
    module
}

#[derive(Default)]
struct DefinitionCounts {
    object_types: usize,
    module_identities: usize,
    object_identities: usize,
    notifications: usize,
    type_defs: usize,
    value_assignments: usize,
    object_groups: usize,
    notification_groups: usize,
    compliances: usize,
    capabilities: usize,
}

impl DefinitionCounts {
    fn from_definitions(definitions: &[ir::Definition]) -> Self {
        let mut counts = Self::default();
        for definition in definitions {
            match definition {
                ir::Definition::ObjectType(_) => counts.object_types += 1,
                ir::Definition::ModuleIdentity(_) => counts.module_identities += 1,
                ir::Definition::ObjectIdentity(_) => counts.object_identities += 1,
                ir::Definition::Notification(_) => counts.notifications += 1,
                ir::Definition::TypeDef(_) => counts.type_defs += 1,
                ir::Definition::ValueAssignment(_) => counts.value_assignments += 1,
                ir::Definition::ObjectGroup(_) => counts.object_groups += 1,
                ir::Definition::NotificationGroup(_) => counts.notification_groups += 1,
                ir::Definition::ModuleCompliance(_) => counts.compliances += 1,
                ir::Definition::AgentCapabilities(_) => counts.capabilities += 1,
                ir::Definition::Unreadable(_) => {}
            }
        }
        counts
    }
}

fn run_phase<F>(phase: &'static str, f: F)
where
    F: FnOnce(),
{
    let span = debug_span!(
        target: "mib_rs::lower",
        "phase",
        component = "lower",
        phase = phase,
    );
    let _guard = span.enter();
    debug!(
        target: "mib_rs::lower",
        component = "lower",
        phase = phase,
        "starting phase",
    );
    f();
}

fn detect_language(module: &ast::Module) -> Language {
    if let Some(language) = base_modules::base_module_from_name(
        module.name.as_ref().map_or("", |name| name.name.as_str()),
    )
    .map(|base| base.language)
    {
        return language;
    }

    let mut has_smiv1_evidence = false;
    let mut has_smiv2_evidence = false;

    for clause in &module.imports {
        match base_modules::base_module_from_name(&clause.from_module.name)
            .map(|base| base.language)
        {
            Some(Language::SMIv1) => has_smiv1_evidence = true,
            Some(Language::SMIv2) => has_smiv2_evidence = true,
            _ => {}
        }
    }

    for definition in &module.body {
        match definition {
            ast::Definition::ModuleIdentity(_) => has_smiv2_evidence = true,
            ast::Definition::TrapType(_) => has_smiv1_evidence = true,
            _ => {}
        }
    }

    match (has_smiv1_evidence, has_smiv2_evidence) {
        (true, false) => Language::SMIv1,
        (false, true) => Language::SMIv2,
        _ => Language::Unknown,
    }
}

fn lower_imports(import_clauses: &[ast::ImportClause]) -> Vec<ir::Import> {
    let mut imports = Vec::new();

    for clause in import_clauses {
        let from_module = &clause.from_module.name;

        for symbol in &clause.symbols {
            imports.push(ir::Import {
                module: from_module.clone(),
                symbol: symbol.name.clone(),
                range: symbol.span,
            });
        }
    }

    imports
}

fn lower_definition(
    def: &ast::Definition,
    ctx: &mut LoweringContext<'_>,
) -> Option<ir::Definition> {
    match def {
        ast::Definition::ObjectType(d) => {
            Some(ir::Definition::ObjectType(lower_object_type(d, ctx)))
        }
        ast::Definition::ModuleIdentity(d) => Some(ir::Definition::ModuleIdentity(
            lower_module_identity(d, ctx),
        )),
        ast::Definition::ObjectIdentity(d) => Some(ir::Definition::ObjectIdentity(
            lower_object_identity(d, ctx),
        )),
        ast::Definition::NotificationType(d) => Some(ir::Definition::Notification(
            lower_notification_type(d, ctx),
        )),
        ast::Definition::TrapType(d) => Some(ir::Definition::Notification(lower_trap_type(d, ctx))),
        ast::Definition::TextualConvention(d) => {
            Some(ir::Definition::TypeDef(lower_textual_convention(d, ctx)))
        }
        ast::Definition::TypeAssignment(d) => {
            Some(ir::Definition::TypeDef(lower_type_assignment(d, ctx)))
        }
        ast::Definition::ValueAssignment(d) => Some(ir::Definition::ValueAssignment(
            lower_value_assignment(d, ctx),
        )),
        ast::Definition::ObjectGroup(d) => {
            Some(ir::Definition::ObjectGroup(lower_object_group(d, ctx)))
        }
        ast::Definition::NotificationGroup(d) => Some(ir::Definition::NotificationGroup(
            lower_notification_group(d, ctx),
        )),
        ast::Definition::ModuleCompliance(d) => Some(ir::Definition::ModuleCompliance(
            lower_module_compliance(d, ctx),
        )),
        ast::Definition::AgentCapabilities(d) => Some(ir::Definition::AgentCapabilities(
            lower_agent_capabilities(d, ctx),
        )),
        ast::Definition::MacroDefinition(d) => {
            if !base_modules::is_base_module(&ctx.module_name) {
                ctx.emit_diagnostic(
                    DiagCode::MacroNotAllowed,
                    d.span,
                    format!(
                        "MACRO definition {:?} not allowed outside base modules",
                        d.name.name
                    ),
                );
            }
            None
        }
        ast::Definition::Unreadable(d) => Some(ir::Definition::Unreadable(ir::Unreadable {
            name: d.name.name.clone(),
            range: d.span,
            is_type: d.is_type,
        })),
        ast::Definition::Error(_) => None,
    }
}

// --- Helper functions ---

fn ident_names(idents: &[ast::Ident]) -> Vec<String> {
    idents.iter().map(|id| id.name.clone()).collect()
}

fn name_refs(idents: &[ast::Ident]) -> Vec<ir::NameRef> {
    idents
        .iter()
        .map(|id| ir::NameRef {
            name: id.name.clone(),
            range: id.span,
        })
        .collect()
}

fn optional_string(qs: &Option<ast::QuotedString>) -> String {
    match qs {
        Some(qs) => qs.value.clone(),
        None => String::new(),
    }
}

fn optional_range(qs: &Option<ast::QuotedString>) -> Option<SourceRange> {
    qs.as_ref().map(|qs| qs.span)
}

fn optional_status_range(s: &Option<ast::StatusClause>) -> Option<SourceRange> {
    s.as_ref().map(|status| status.span)
}

fn check_empty_optional(
    ctx: &mut LoweringContext<'_>,
    qs: &Option<ast::QuotedString>,
    range: SourceRange,
    def_name: &str,
    clause: &str,
    code: DiagCode,
) {
    if let Some(qs) = qs
        && qs.value.is_empty()
    {
        ctx.emit_diagnostic(
            code,
            range,
            format!("{:?}: empty {} clause", def_name, clause),
        );
    }
}

fn check_empty_required(
    ctx: &mut LoweringContext<'_>,
    value: &str,
    range: SourceRange,
    def_name: &str,
    clause: &str,
    code: DiagCode,
) {
    if value.is_empty() {
        ctx.emit_diagnostic(
            code,
            range,
            format!("{:?}: empty {} clause", def_name, clause),
        );
    }
}

/// Check required DESCRIPTION and optional REFERENCE for emptiness.
/// Used by most SMIv2 definition types.
fn check_description_reference(
    ctx: &mut LoweringContext<'_>,
    description: &str,
    reference: &Option<ast::QuotedString>,
    range: SourceRange,
    def_name: &str,
) {
    check_empty_required(
        ctx,
        description,
        range,
        def_name,
        "DESCRIPTION",
        DiagCode::EmptyDescription,
    );
    check_empty_optional(
        ctx,
        reference,
        range,
        def_name,
        "REFERENCE",
        DiagCode::EmptyReference,
    );
}

/// Check optional DESCRIPTION and optional REFERENCE for emptiness.
/// Used by definition types where DESCRIPTION is optional (e.g. OBJECT-TYPE, TRAP-TYPE).
fn check_optional_description_reference(
    ctx: &mut LoweringContext<'_>,
    description: &Option<ast::QuotedString>,
    reference: &Option<ast::QuotedString>,
    range: SourceRange,
    def_name: &str,
) {
    check_empty_optional(
        ctx,
        description,
        range,
        def_name,
        "DESCRIPTION",
        DiagCode::EmptyDescription,
    );
    check_empty_optional(
        ctx,
        reference,
        range,
        def_name,
        "REFERENCE",
        DiagCode::EmptyReference,
    );
}

fn check_module_name_suffix(ctx: &mut LoweringContext<'_>, module: &ir::Module) {
    if module.language != Language::SMIv2 || base_modules::is_base_module(&module.name) {
        return;
    }
    if !module.name.ends_with("-MIB") {
        ctx.emit_diagnostic(
            DiagCode::ModuleNameSuffix,
            module.range.expect("lowered source module has a range"),
            format!("module name {:?} does not end with -MIB", module.name),
        );
    }
}

fn check_module_identity_structure(ctx: &mut LoweringContext<'_>, module: &ir::Module) {
    let mut module_identities: Vec<(usize, &ir::ModuleIdentity)> = Vec::new();
    for (i, def) in module.definitions.iter().enumerate() {
        if let ir::Definition::ModuleIdentity(mi) = def {
            module_identities.push((i, mi));
        }
    }

    if module_identities.is_empty() {
        ctx.emit_diagnostic(
            DiagCode::MissingModuleIdentity,
            module.range.expect("lowered source module has a range"),
            format!("SMIv2 module {} lacks MODULE-IDENTITY", module.name),
        );
        return;
    }

    let (first_index, first_mi) = module_identities[0];

    if first_index > 0 {
        ctx.emit_diagnostic(
            DiagCode::ModuleIdentityNotFirst,
            first_mi.range,
            format!(
                "MODULE-IDENTITY should be the first definition in {}",
                module.name
            ),
        );
    }

    for &(_, mi) in &module_identities[1..] {
        ctx.emit_diagnostic(
            DiagCode::ModuleIdentityMultiple,
            mi.range,
            format!("multiple MODULE-IDENTITY definitions in {}", module.name),
        );
    }
}

fn check_module_identity_dates(ctx: &mut LoweringContext<'_>, ast_module: &ast::Module) {
    for def in &ast_module.body {
        let ast::Definition::ModuleIdentity(mi) = def else {
            continue;
        };

        let revision_dates: Vec<(String, SourceRange)> = mi
            .revisions
            .iter()
            .map(|r| (r.date.value.clone(), r.date.span))
            .collect();
        dates::check_module_identity_dates(
            ctx,
            &mi.last_updated.value,
            mi.last_updated.span,
            &revision_dates,
        );
        check_revision_last_updated(ctx, mi);
    }
}

fn check_revision_last_updated(ctx: &mut LoweringContext<'_>, mi: &ast::ModuleIdentityDef) {
    if mi.last_updated.value.is_empty() {
        return;
    }
    for r in &mi.revisions {
        if r.date.value == mi.last_updated.value {
            return;
        }
    }
    ctx.emit_diagnostic(
        DiagCode::RevisionLastUpdated,
        mi.span,
        format!(
            "revision for LAST-UPDATED {} is missing",
            mi.last_updated.value
        ),
    );
}

fn check_macro_imports(
    ctx: &mut LoweringContext<'_>,
    ast_module: &ast::Module,
    module: &ir::Module,
) {
    let mut imported_macros = HashSet::new();
    for clause in &ast_module.imports {
        for sym in &clause.symbols {
            match sym.name.as_str() {
                "MODULE-IDENTITY" | "OBJECT-IDENTITY" | "OBJECT-TYPE" | "NOTIFICATION-TYPE"
                | "TEXTUAL-CONVENTION" | "OBJECT-GROUP" | "NOTIFICATION-GROUP"
                | "MODULE-COMPLIANCE" | "AGENT-CAPABILITIES" => {
                    imported_macros.insert(sym.name.as_str());
                }
                _ => {}
            }
        }
    }

    let mut used_macros = HashSet::new();
    for def in &module.definitions {
        match def {
            ir::Definition::ModuleIdentity(_) => {
                used_macros.insert("MODULE-IDENTITY");
            }
            ir::Definition::ObjectIdentity(_) => {
                used_macros.insert("OBJECT-IDENTITY");
            }
            ir::Definition::ObjectType(_) => {
                used_macros.insert("OBJECT-TYPE");
            }
            ir::Definition::Notification(n) => {
                if n.trap_info.is_none() {
                    used_macros.insert("NOTIFICATION-TYPE");
                }
            }
            ir::Definition::TypeDef(td) => {
                if td.is_textual_convention {
                    used_macros.insert("TEXTUAL-CONVENTION");
                }
            }
            ir::Definition::ObjectGroup(_) => {
                used_macros.insert("OBJECT-GROUP");
            }
            ir::Definition::NotificationGroup(_) => {
                used_macros.insert("NOTIFICATION-GROUP");
            }
            ir::Definition::ModuleCompliance(_) => {
                used_macros.insert("MODULE-COMPLIANCE");
            }
            ir::Definition::AgentCapabilities(_) => {
                used_macros.insert("AGENT-CAPABILITIES");
            }
            ir::Definition::ValueAssignment(_) | ir::Definition::Unreadable(_) => {}
        }
    }

    for macro_name in &used_macros {
        if !imported_macros.contains(macro_name) {
            ctx.emit_diagnostic(
                DiagCode::MacroNotImported,
                module.range.expect("lowered source module has a range"),
                format!("{} used but not imported in {}", macro_name, module.name),
            );
        }
    }
}

// --- Definition lowering ---

fn lower_object_type(def: &ast::ObjectTypeDef, ctx: &mut LoweringContext<'_>) -> ir::ObjectType {
    let name = &def.name.name;
    check_optional_description_reference(ctx, &def.description, &def.reference, def.span, name);
    check_empty_optional(
        ctx,
        &def.units,
        def.span,
        name,
        "UNITS",
        DiagCode::EmptyUnits,
    );

    let augments = def
        .augments
        .as_ref()
        .map(|a| a.target.name.clone())
        .unwrap_or_default();

    let access = def.access.as_ref().map(|a| a.value).unwrap_or_default();
    let access_keyword = def.access.as_ref().map(|a| a.keyword).unwrap_or_default();
    let syntax = if let Some(s) = def.syntax.as_ref() {
        lower_type_syntax(&s.syntax, ctx)
    } else {
        // Go lowering emits unknown-type-syntax for malformed/missing syntax and
        // falls back to OCTET STRING.
        ctx.emit_diagnostic(
            DiagCode::UnknownTypeSyntax,
            def.span,
            "unknown type syntax <missing>, defaulting to OCTET STRING".to_string(),
        );
        ir::TypeSyntax::OctetString { range: def.span }
    };

    ir::ObjectType {
        name: name.clone(),
        range: def.span,
        syntax,
        units: optional_string(&def.units),
        access,
        access_keyword,
        status: def
            .status
            .as_ref()
            .map(|s| s.value)
            .unwrap_or(Status::Current),
        description: optional_string(&def.description),
        has_description: def.description.is_some(),
        reference: optional_string(&def.reference),
        index: lower_index_clause(&def.index),
        augments,
        defval: lower_optional_defval(&def.defval, ctx),
        oid: lower_oid_assignment(&def.oid),
        syntax_range: def.syntax.as_ref().map(|syntax| syntax.span),
        access_range: def.access.as_ref().map(|access| access.span),
        status_range: optional_status_range(&def.status),
        description_range: optional_range(&def.description),
        units_range: optional_range(&def.units),
        reference_range: optional_range(&def.reference),
        index_range: def.index.as_ref().map(|index| index.span),
        augments_range: def.augments.as_ref().map(|augments| augments.span),
        defval_range: def.defval.as_ref().map(|defval| defval.span),
    }
}

fn lower_module_identity(
    def: &ast::ModuleIdentityDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::ModuleIdentity {
    let name = &def.name.name;
    check_empty_required(
        ctx,
        &def.description.value,
        def.span,
        name,
        "DESCRIPTION",
        DiagCode::EmptyDescription,
    );
    check_empty_required(
        ctx,
        &def.organization.value,
        def.span,
        name,
        "ORGANIZATION",
        DiagCode::EmptyOrganization,
    );
    check_empty_required(
        ctx,
        &def.contact_info.value,
        def.span,
        name,
        "CONTACT-INFO",
        DiagCode::EmptyContact,
    );

    let revisions = def
        .revisions
        .iter()
        .map(|r| {
            check_empty_required(
                ctx,
                &r.description.value,
                r.span,
                name,
                "REVISION DESCRIPTION",
                DiagCode::EmptyRevisionDescription,
            );
            ir::Revision {
                date: r.date.value.clone(),
                description: r.description.value.clone(),
                range: r.span,
            }
        })
        .collect();

    ir::ModuleIdentity {
        name: name.clone(),
        range: def.span,
        last_updated: def.last_updated.value.clone(),
        organization: def.organization.value.clone(),
        contact_info: def.contact_info.value.clone(),
        description: def.description.value.clone(),
        revisions,
        oid: lower_oid_assignment(&def.oid),
    }
}

fn lower_object_identity(
    def: &ast::ObjectIdentityDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::ObjectIdentity {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);

    ir::ObjectIdentity {
        name: name.clone(),
        range: def.span,
        status: def.status.value,
        description: def.description.value.clone(),
        reference: optional_string(&def.reference),
        oid: lower_oid_assignment(&def.oid),
    }
}

fn lower_notification_type(
    def: &ast::NotificationTypeDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::Notification {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);

    let oid = lower_oid_assignment(&def.oid);
    ir::Notification {
        name: name.clone(),
        range: def.span,
        objects: ident_names(&def.objects),
        status: def.status.value,
        description: def.description.value.clone(),
        has_description: true,
        reference: optional_string(&def.reference),
        trap_info: None,
        oid: Some(oid),
    }
}

fn lower_trap_type(def: &ast::TrapTypeDef, ctx: &mut LoweringContext<'_>) -> ir::Notification {
    let name = &def.name.name;
    check_optional_description_reference(ctx, &def.description, &def.reference, def.span, name);

    ir::Notification {
        name: name.clone(),
        range: def.span,
        objects: ident_names(&def.variables),
        status: Status::Current,
        description: optional_string(&def.description),
        has_description: def.description.is_some(),
        reference: optional_string(&def.reference),
        trap_info: Some(ir::TrapInfo {
            enterprise: def.enterprise.name.clone(),
            trap_number: def.trap_number,
        }),
        oid: None,
    }
}

fn lower_textual_convention(
    def: &ast::TextualConventionDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::TypeDef {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);
    check_empty_optional(
        ctx,
        &def.display_hint,
        def.span,
        name,
        "DISPLAY-HINT",
        DiagCode::EmptyFormat,
    );

    ir::TypeDef {
        name: name.clone(),
        range: def.span,
        syntax: lower_type_syntax(&def.syntax.syntax, ctx),
        base_type: None,
        display_hint: optional_string(&def.display_hint),
        status: def.status.value,
        description: def.description.value.clone(),
        reference: optional_string(&def.reference),
        is_textual_convention: true,
        syntax_range: def.syntax.span,
        status_range: Some(def.status.span),
        description_range: Some(def.description.span),
        reference_range: optional_range(&def.reference),
        display_hint_range: optional_range(&def.display_hint),
    }
}

fn lower_type_assignment(
    def: &ast::TypeAssignmentDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::TypeDef {
    ir::TypeDef {
        name: def.name.name.clone(),
        range: def.span,
        syntax: lower_type_syntax(&def.syntax, ctx),
        base_type: None,
        display_hint: String::new(),
        status: Status::Current,
        description: String::new(),
        reference: String::new(),
        is_textual_convention: false,
        syntax_range: def.syntax.span(),
        status_range: None,
        description_range: None,
        reference_range: None,
        display_hint_range: None,
    }
}

fn lower_value_assignment(
    def: &ast::ValueAssignmentDef,
    _ctx: &mut LoweringContext<'_>,
) -> ir::ValueAssignment {
    ir::ValueAssignment {
        name: def.name.name.clone(),
        range: def.span,
        oid: lower_oid_assignment(&def.oid),
        description: String::new(),
        reference: String::new(),
    }
}

fn lower_object_group(def: &ast::ObjectGroupDef, ctx: &mut LoweringContext<'_>) -> ir::ObjectGroup {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);

    ir::ObjectGroup {
        name: name.clone(),
        range: def.span,
        objects: name_refs(&def.objects),
        status: def.status.value,
        description: def.description.value.clone(),
        reference: optional_string(&def.reference),
        oid: lower_oid_assignment(&def.oid),
    }
}

fn lower_notification_group(
    def: &ast::NotificationGroupDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::NotificationGroup {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);

    ir::NotificationGroup {
        name: name.clone(),
        range: def.span,
        notifications: name_refs(&def.notifications),
        status: def.status.value,
        description: def.description.value.clone(),
        reference: optional_string(&def.reference),
        oid: lower_oid_assignment(&def.oid),
    }
}

fn lower_module_compliance(
    def: &ast::ModuleComplianceDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::ModuleCompliance {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);

    let modules = def
        .modules
        .iter()
        .map(|m| lower_compliance_module(m, ctx))
        .collect();

    ir::ModuleCompliance {
        name: name.clone(),
        range: def.span,
        status: def.status.value,
        description: def.description.value.clone(),
        reference: optional_string(&def.reference),
        modules,
        oid: lower_oid_assignment(&def.oid),
    }
}

fn lower_compliance_module(
    m: &ast::ComplianceModule,
    ctx: &mut LoweringContext<'_>,
) -> ir::ComplianceModule {
    let mut groups = Vec::new();
    let mut objects = Vec::new();

    for c in &m.compliances {
        match c {
            ast::Compliance::Group(g) => {
                groups.push(ir::ComplianceGroup {
                    group: g.group.name.clone(),
                    description: g.description.value.clone(),
                    range: g.span,
                });
            }
            ast::Compliance::Object(o) => {
                objects.push(lower_compliance_object(o, ctx));
            }
        }
    }

    let module_name = m
        .module_name
        .as_ref()
        .map(|n| n.name.clone())
        .unwrap_or_default();

    ir::ComplianceModule {
        module_name,
        mandatory_groups: ident_names(&m.mandatory_groups),
        mandatory_group_ranges: m.mandatory_groups.iter().map(|g| g.span).collect(),
        groups,
        objects,
        range: m.span,
    }
}

fn lower_compliance_object(
    o: &ast::ComplianceObject,
    ctx: &mut LoweringContext<'_>,
) -> ir::ComplianceObject {
    ir::ComplianceObject {
        object: o.object.name.clone(),
        syntax: o.syntax.as_ref().map(|s| lower_type_syntax(&s.syntax, ctx)),
        write_syntax: o
            .write_syntax
            .as_ref()
            .map(|s| lower_type_syntax(&s.syntax, ctx)),
        min_access: o.min_access.as_ref().map(|a| a.value),
        description: o.description.value.clone(),
        range: o.span,
    }
}

fn lower_agent_capabilities(
    def: &ast::AgentCapabilitiesDef,
    ctx: &mut LoweringContext<'_>,
) -> ir::AgentCapabilities {
    let name = &def.name.name;
    check_description_reference(ctx, &def.description.value, &def.reference, def.span, name);

    let supports = def
        .supports
        .iter()
        .map(|s| lower_supports_module(s, ctx))
        .collect();

    ir::AgentCapabilities {
        name: name.clone(),
        range: def.span,
        product_release: def.product_release.value.clone(),
        status: def.status.value,
        description: def.description.value.clone(),
        reference: optional_string(&def.reference),
        supports,
        oid: lower_oid_assignment(&def.oid),
    }
}

fn lower_supports_module(
    s: &ast::SupportsModule,
    ctx: &mut LoweringContext<'_>,
) -> ir::SupportsModule {
    let variations = s
        .variations
        .iter()
        .map(|v| lower_variation(v, ctx))
        .collect();

    ir::SupportsModule {
        module_name: s.module_name.name.clone(),
        includes: name_refs(&s.includes),
        variations,
        range: s.span,
    }
}

fn lower_variation(v: &ast::Variation, ctx: &mut LoweringContext<'_>) -> ir::Variation {
    ir::Variation {
        name: v.name.name.clone(),
        syntax: v.syntax.as_ref().map(|s| lower_type_syntax(&s.syntax, ctx)),
        write_syntax: v
            .write_syntax
            .as_ref()
            .map(|s| lower_type_syntax(&s.syntax, ctx)),
        access: v.access.as_ref().map(|a| a.value),
        creation_requires: name_refs(&v.creation_requires),
        defval: lower_optional_defval(&v.defval, ctx),
        description: v.description.value.clone(),
        range: v.span,
    }
}

// --- Type syntax lowering ---

/// Why a number is no position of a bit.
pub(crate) fn bad_bit(position: i64, name: &str) -> Option<(DiagCode, String)> {
    if position < 0 {
        let message = format!("negative BITS position {position} for {name:?}");
        return Some((DiagCode::BitsNumberNegative, message));
    }
    let max = 65535 * 8 - 1;
    (position > max).then(|| {
        let message = format!("BITS position {position} for {name:?} exceeds maximum ({max})");
        (DiagCode::BitsNumberTooLarge, message)
    })
}

fn lower_type_syntax(syntax: &ast::TypeSyntax, ctx: &mut LoweringContext<'_>) -> ir::TypeSyntax {
    match syntax {
        ast::TypeSyntax::TypeRef(ident) => ir::TypeSyntax::TypeRef {
            name: ident.name.clone(),
            range: ident.span,
        },

        ast::TypeSyntax::IntegerEnum {
            base,
            named_numbers,
            span,
        } => {
            let mut seen_names = HashSet::new();
            let mut seen_values = HashSet::new();
            let mut lowered = Vec::with_capacity(named_numbers.len());

            for nn in named_numbers {
                if !seen_names.insert(&nn.name.name) {
                    ctx.emit_diagnostic(
                        DiagCode::EnumNameRedefinition,
                        nn.span,
                        format!("duplicate enum name {:?}", nn.name.name),
                    );
                }
                if !seen_values.insert(nn.value) {
                    ctx.emit_diagnostic(
                        DiagCode::EnumValueRedefinition,
                        nn.span,
                        format!("duplicate enum value {}", nn.value),
                    );
                }
                if i32::try_from(nn.value).is_err() {
                    ctx.emit_diagnostic(
                        DiagCode::EnumValueOutOfRange,
                        nn.span,
                        format!("enum value {} is outside the Integer32 range", nn.value),
                    );
                }
                if nn.value == 0 && ctx.language == Language::SMIv1 {
                    ctx.emit_diagnostic(
                        DiagCode::EnumZero,
                        nn.span,
                        format!(
                            "enumeration contains zero value {:?}(0) in SMIv1 module",
                            nn.name.name
                        ),
                    );
                }
                lowered.push(ir::NamedNumber {
                    name: nn.name.name.clone(),
                    value: nn.value,
                    range: nn.span,
                });
            }

            let base_name = base.as_ref().map(|b| b.name.clone()).unwrap_or_default();

            ir::TypeSyntax::IntegerEnum {
                base: base_name,
                base_range: base.as_ref().map(|base| base.span),
                named_numbers: lowered,
                range: *span,
            }
        }

        ast::TypeSyntax::Bits { named_bits, span } => {
            let mut seen_names = HashSet::new();
            let mut seen_positions = HashSet::new();
            let mut lowered = Vec::with_capacity(named_bits.len());

            for nb in named_bits {
                if !seen_names.insert(&nb.name.name) {
                    ctx.emit_diagnostic(
                        DiagCode::BitsNameRedefinition,
                        nb.span,
                        format!("duplicate BITS name {:?}", nb.name.name),
                    );
                }
                if !seen_positions.insert(nb.value) {
                    ctx.emit_diagnostic(
                        DiagCode::BitsValueRedefinition,
                        nb.span,
                        format!("duplicate BITS position {}", nb.value),
                    );
                }
                let pos = nb.value;
                let position = if let Some((code, message)) = bad_bit(pos, &nb.name.name) {
                    ctx.emit_diagnostic(code, nb.span, message);
                    continue;
                } else {
                    if pos >= 128 {
                        ctx.emit_diagnostic(
                            DiagCode::BitsNumberLarge,
                            nb.span,
                            format!(
                                "BITS position {} for {:?} may cause interoperability problems",
                                pos, nb.name.name
                            ),
                        );
                    }
                    pos as u32
                };
                lowered.push(ir::NamedBit {
                    name: nb.name.name.clone(),
                    position,
                    range: nb.span,
                });
            }

            ir::TypeSyntax::Bits {
                named_bits: lowered,
                range: *span,
            }
        }

        ast::TypeSyntax::Constrained {
            base,
            constraint,
            span,
        } => ir::TypeSyntax::Constrained {
            base: Box::new(lower_type_syntax(base, ctx)),
            constraint: lower_constraint(constraint, ctx),
            range: *span,
        },

        ast::TypeSyntax::SequenceOf { entry_type, span } => ir::TypeSyntax::SequenceOf {
            entry_type: entry_type.name.clone(),
            entry_type_range: entry_type.span,
            range: *span,
        },

        ast::TypeSyntax::Sequence { fields, span } => {
            let lowered = fields
                .iter()
                .map(|f| ir::SequenceField {
                    name: f.name.name.clone(),
                    syntax: lower_type_syntax(&f.syntax, ctx),
                    range: f.span,
                })
                .collect();
            ir::TypeSyntax::Sequence {
                fields: lowered,
                range: *span,
            }
        }

        ast::TypeSyntax::Choice {
            alternatives, span, ..
        } => {
            if !base_modules::is_base_module(&ctx.module_name) {
                ctx.emit_diagnostic(
                    DiagCode::ChoiceNotAllowed,
                    *span,
                    format!(
                        "CHOICE type not allowed outside base module {:?}",
                        ctx.module_name
                    ),
                );
            }
            if let Some(first) = alternatives.first() {
                lower_type_syntax(&first.syntax, ctx)
            } else {
                ir::TypeSyntax::OctetString { range: *span }
            }
        }

        ast::TypeSyntax::Tagged {
            underlying, span, ..
        } => {
            if !base_modules::is_base_module(&ctx.module_name) {
                ctx.emit_diagnostic(
                    DiagCode::TaggedTypeNotAllowed,
                    *span,
                    format!(
                        "tagged type not allowed outside base module {:?}",
                        ctx.module_name
                    ),
                );
            }
            lower_type_syntax(underlying, ctx)
        }

        ast::TypeSyntax::OctetString { span } => ir::TypeSyntax::OctetString { range: *span },
        ast::TypeSyntax::ObjectIdentifier { span } => {
            ir::TypeSyntax::ObjectIdentifier { range: *span }
        }
    }
}

fn lower_constraint(constraint: &ast::Constraint, ctx: &mut LoweringContext<'_>) -> ir::Constraint {
    match constraint {
        ast::Constraint::Size { ranges, span } => ir::Constraint::Size {
            ranges: lower_ranges(ranges, ctx),
            range: *span,
        },
        ast::Constraint::Range { ranges, span } => ir::Constraint::Range {
            ranges: lower_ranges(ranges, ctx),
            range: *span,
        },
    }
}

fn lower_ranges(ranges: &[ast::Range], ctx: &mut LoweringContext<'_>) -> Vec<ir::Range> {
    ranges.iter().map(|r| lower_range(r, ctx)).collect()
}

fn lower_range(r: &ast::Range, ctx: &mut LoweringContext<'_>) -> ir::Range {
    ir::Range {
        min: lower_range_value(&r.min, ctx),
        max: r.max.as_ref().map(|v| lower_range_value(v, ctx)),
        range: r.span,
    }
}

fn lower_range_value(value: &ast::RangeValue, ctx: &mut LoweringContext<'_>) -> ir::RangeValue {
    match value {
        ast::RangeValue::Signed(v) => ir::RangeValue::Signed(*v),
        ast::RangeValue::Unsigned(v) => ir::RangeValue::Unsigned(*v),
        ast::RangeValue::Named(ident) => match ident.name.as_str() {
            "MIN" => {
                ctx.emit_diagnostic(
                    DiagCode::MinMaxRange,
                    ident.span,
                    "MIN is not valid in SMI constraints; preserving it as an open endpoint"
                        .to_string(),
                );
                ir::RangeValue::Min
            }
            "MAX" => {
                ctx.emit_diagnostic(
                    DiagCode::MinMaxRange,
                    ident.span,
                    "MAX is not valid in SMI constraints; preserving it as an open endpoint"
                        .to_string(),
                );
                ir::RangeValue::Max
            }
            _ => {
                ctx.emit_diagnostic(
                    DiagCode::UnknownRangeValue,
                    ident.span,
                    format!(
                        "unknown range identifier {}, preserving it as unresolved",
                        ident.name
                    ),
                );
                ir::RangeValue::Raw(ident.name.clone())
            }
        },
        ast::RangeValue::Raw(value) => ir::RangeValue::Raw(value.clone()),
    }
}

// --- OID lowering ---

fn lower_oid_assignment(oid: &ast::OidAssignment) -> ir::OidAssignment {
    ir::OidAssignment {
        components: oid.components.iter().map(lower_oid_component).collect(),
        range: oid.span,
    }
}

fn lower_oid_component(comp: &ast::OidComponent) -> ir::OidComponent {
    match comp {
        ast::OidComponent::Name(ident) => ir::OidComponent::Name {
            name: ident.name.clone(),
            range: ident.span,
        },
        ast::OidComponent::Number { value, span } => ir::OidComponent::Number {
            value: *value,
            range: *span,
        },
        ast::OidComponent::NamedNumber { name, num, span } => ir::OidComponent::NamedNumber {
            name: name.name.clone(),
            number: *num,
            name_range: name.span,
            range: *span,
        },
        ast::OidComponent::QualifiedName {
            module_name,
            name,
            span,
        } => ir::OidComponent::QualifiedName {
            module: module_name.name.clone(),
            name: name.name.clone(),
            range: *span,
        },
        ast::OidComponent::QualifiedNamedNumber {
            module_name,
            name,
            num,
            span,
        } => ir::OidComponent::QualifiedNamedNumber {
            module: module_name.name.clone(),
            name: name.name.clone(),
            number: *num,
            name_range: SourceRange::cover(module_name.span, name.span)
                .expect("qualified OID name parts share one source"),
            range: *span,
        },
    }
}

// --- Index + DefVal lowering ---

fn lower_index_clause(clause: &Option<ast::IndexClause>) -> Vec<ir::IndexItem> {
    match clause {
        Some(clause) => clause
            .items
            .iter()
            .map(|idx| ir::IndexItem {
                implied: idx.implied,
                object: idx.object.name.clone(),
                range: idx.span,
            })
            .collect(),
        None => Vec::new(),
    }
}

fn lower_optional_defval(
    clause: &Option<ast::DefValClause>,
    ctx: &mut LoweringContext<'_>,
) -> Option<ir::DefVal> {
    clause.as_ref().map(|c| lower_defval(&c.value, ctx))
}

fn lower_defval(content: &ast::DefVal, _ctx: &mut LoweringContext<'_>) -> ir::DefVal {
    match content {
        ast::DefVal::Integer(v) => ir::DefVal::Integer(*v),
        ast::DefVal::Unsigned(v) => ir::DefVal::Unsigned(*v),
        ast::DefVal::String(qs) => ir::DefVal::String(qs.value.clone()),
        ast::DefVal::Identifier(ident) => ir::DefVal::Enum(ident.name.clone()),
        ast::DefVal::Bits { labels, .. } => ir::DefVal::Bits {
            labels: labels.iter().map(|l| l.name.clone()).collect(),
        },
        ast::DefVal::HexString { content, .. } => ir::DefVal::HexString(content.clone()),
        ast::DefVal::BinaryString { content, .. } => ir::DefVal::BinaryString(content.clone()),
        ast::DefVal::ObjectIdentifier { components, .. } => ir::DefVal::OidValue {
            components: components.iter().map(lower_oid_component).collect(),
        },
        ast::DefVal::Unparsed { .. } => ir::DefVal::Unparsed,
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use crate::source::{SourceOrigin, SourceSet};
    use crate::types::{Access, AccessKeyword, DiagCode, DiagnosticConfig};

    use super::*;

    #[test]
    fn lowering_diagnostic_retains_exact_range_and_module() {
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("lowering-diagnostic"),
                "lowering-diagnostic",
                Arc::from(&b"abcde"[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let range = document.range(1..4).unwrap();
        let config = DiagnosticConfig::verbose();
        let mut context = LoweringContext::new(document, &config);
        context.module_name = "TEST-MIB".to_string();

        context.emit_diagnostic(DiagCode::EmptyDescription, range, "test".to_string());

        assert_eq!(context.diagnostics.len(), 1);
        assert_eq!(context.diagnostics[0].range, Some(range));
        assert_eq!(context.diagnostics[0].module.as_deref(), Some("TEST-MIB"));
    }

    #[test]
    fn group_members_retain_identifier_ranges() {
        let source = br#"GROUP-RANGES-MIB DEFINITIONS ::= BEGIN
badObjectGroup OBJECT-GROUP
    OBJECTS {
        missingObjectOne,
        missingObjectTwo
    }
    STATUS current
    DESCRIPTION "Test object group."
    ::= { 1 3 6 1 }

badNotificationGroup NOTIFICATION-GROUP
    NOTIFICATIONS {
        missingNotificationOne,
        missingNotificationTwo
    }
    STATUS current
    DESCRIPTION "Test notification group."
    ::= { 1 3 6 2 }
END
"#;
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("group-ranges"),
                "group-ranges",
                Arc::from(&source[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let config = DiagnosticConfig::verbose();
        let parsed = crate::parser::parse(document, &config)
            .into_iter()
            .next()
            .expect("module should parse");
        let lowered = lower(parsed, document, &config);

        let ir::Definition::ObjectGroup(object_group) = &lowered.definitions[0] else {
            panic!("expected object group");
        };
        assert_eq!(object_group.objects.len(), 2);
        assert_eq!(object_group.objects[0].name, "missingObjectOne");
        assert_eq!(object_group.objects[1].name, "missingObjectTwo");
        assert_eq!(
            document.slice(object_group.objects[0].range).unwrap(),
            b"missingObjectOne"
        );
        assert_eq!(
            document.slice(object_group.objects[1].range).unwrap(),
            b"missingObjectTwo"
        );
        let first_object_line = document
            .byte_position(object_group.objects[0].range.start())
            .unwrap()
            .line();
        let second_object_line = document
            .byte_position(object_group.objects[1].range.start())
            .unwrap()
            .line();
        assert_ne!(first_object_line, second_object_line);

        let ir::Definition::NotificationGroup(notification_group) = &lowered.definitions[1] else {
            panic!("expected notification group");
        };
        assert_eq!(notification_group.notifications.len(), 2);
        assert_eq!(
            document
                .slice(notification_group.notifications[0].range)
                .unwrap(),
            b"missingNotificationOne"
        );
        assert_eq!(
            document
                .slice(notification_group.notifications[1].range)
                .unwrap(),
            b"missingNotificationTwo"
        );
        let first_notification_line = document
            .byte_position(notification_group.notifications[0].range.start())
            .unwrap()
            .line();
        let second_notification_line = document
            .byte_position(notification_group.notifications[1].range.start())
            .unwrap()
            .line();
        assert_ne!(first_notification_line, second_notification_line);
    }

    #[test]
    fn capabilities_includes_retain_identifier_ranges() {
        let source = br#"CAPABILITIES-RANGES-MIB DEFINITIONS ::= BEGIN
testCapabilities AGENT-CAPABILITIES
    PRODUCT-RELEASE "test"
    STATUS current
    DESCRIPTION "Test capabilities."
    SUPPORTS TARGET-MIB
        INCLUDES {
            firstGroup,
            secondGroup
        }
    ::= { 1 3 6 1 }
END
"#;
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("capabilities-ranges"),
                "capabilities-ranges",
                Arc::from(&source[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let config = DiagnosticConfig::verbose();
        let parsed = crate::parser::parse(document, &config)
            .into_iter()
            .next()
            .expect("module should parse");
        let lowered = lower(parsed, document, &config);

        let ir::Definition::AgentCapabilities(capabilities) = &lowered.definitions[0] else {
            panic!("expected agent capabilities");
        };
        let includes = &capabilities.supports[0].includes;
        assert_eq!(includes.len(), 2);
        assert_eq!(includes[0].name, "firstGroup");
        assert_eq!(includes[1].name, "secondGroup");
        assert_eq!(document.slice(includes[0].range).unwrap(), b"firstGroup");
        assert_eq!(document.slice(includes[1].range).unwrap(), b"secondGroup");
        let first_line = document
            .byte_position(includes[0].range.start())
            .unwrap()
            .line();
        let second_line = document
            .byte_position(includes[1].range.start())
            .unwrap()
            .line();
        assert_ne!(first_line, second_line);
    }

    #[test]
    fn capabilities_creation_requires_retain_identifier_ranges() {
        let source = br#"CAPABILITIES-RANGES-MIB DEFINITIONS ::= BEGIN
testCapabilities AGENT-CAPABILITIES
    PRODUCT-RELEASE "test"
    STATUS current
    DESCRIPTION "Test capabilities."
    SUPPORTS TARGET-MIB
        INCLUDES { testGroup }
        VARIATION targetObject
            CREATION-REQUIRES {
                firstObject,
                secondObject,
                firstObject
            }
            DESCRIPTION "Test variation."
    ::= { 1 3 6 1 }
END
"#;
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("creation-requires-ranges"),
                "creation-requires-ranges",
                Arc::from(&source[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let config = DiagnosticConfig::verbose();
        let parsed = crate::parser::parse(document, &config)
            .into_iter()
            .next()
            .expect("module should parse");
        let lowered = lower(parsed, document, &config);

        let ir::Definition::AgentCapabilities(capabilities) = &lowered.definitions[0] else {
            panic!("expected agent capabilities");
        };
        let creation_requires = &capabilities.supports[0].variations[0].creation_requires;
        assert_eq!(creation_requires.len(), 3);
        assert_eq!(creation_requires[0].name, "firstObject");
        assert_eq!(creation_requires[1].name, "secondObject");
        assert_eq!(creation_requires[2].name, "firstObject");
        for reference in creation_requires {
            assert_eq!(
                document.slice(reference.range).unwrap(),
                reference.name.as_bytes()
            );
        }
        assert_ne!(creation_requires[0].range, creation_requires[2].range);
        assert_eq!(
            document
                .byte_position(creation_requires[0].range.start())
                .unwrap()
                .line(),
            9
        );
        assert_eq!(
            document
                .byte_position(creation_requires[1].range.start())
                .unwrap()
                .line(),
            10
        );
        assert_eq!(
            document
                .byte_position(creation_requires[2].range.start())
                .unwrap()
                .line(),
            11
        );
    }

    #[test]
    fn malformed_unnamed_module_diagnostic_remains_unattributed() {
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("malformed-header"),
                "malformed-header",
                Arc::from(&b"BAD HEADER"[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let config = DiagnosticConfig::verbose();
        let parsed = crate::parser::parse(document, &config)
            .into_iter()
            .next()
            .unwrap();
        assert!(parsed.name.is_none());
        assert!(
            parsed
                .diagnostics
                .iter()
                .all(|diagnostic| diagnostic.module.is_none())
        );

        let lowered = lower(parsed, document, &config);

        assert!(lowered.name.is_empty());
        assert!(!lowered.diagnostics.is_empty());
        assert!(
            lowered
                .diagnostics
                .iter()
                .all(|diagnostic| diagnostic.module.is_none())
        );
    }

    #[test]
    fn object_type_missing_syntax_emits_unknown_type_syntax() {
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("missing-syntax"),
                "missing-syntax",
                Arc::from(&b""[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let range = document.empty_range(0).unwrap();
        let mut module = ast::Module::new(
            ast::Ident {
                name: "TEST-MIB".to_string(),
                span: range,
            },
            range,
        );
        module
            .body
            .push(ast::Definition::ObjectType(Box::new(ast::ObjectTypeDef {
                name: ast::Ident {
                    name: "testObject".to_string(),
                    span: range,
                },
                span: range,
                syntax: None,
                units: None,
                access: Some(ast::AccessClause {
                    keyword: AccessKeyword::Access,
                    value: Access::ReadOnly,
                    span: range,
                }),
                status: None,
                description: None,
                reference: None,
                index: None,
                augments: None,
                defval: None,
                oid: ast::OidAssignment {
                    components: vec![ast::OidComponent::Number {
                        value: 1,
                        span: range,
                    }],
                    span: range,
                },
            })));

        let cfg = DiagnosticConfig::verbose();
        let lowered = lower(module, document, &cfg);

        assert_eq!(lowered.range.unwrap().source(), document.id());
        assert_eq!(lowered.source_id, Some(document.id()));
        let ir::Definition::ObjectType(object) = &lowered.definitions[0] else {
            panic!("expected object type");
        };
        assert_eq!(object.range.source(), document.id());
        assert_eq!(object.syntax.range().source(), document.id());
        assert!(object.syntax_range.is_none());
        assert!(object.access_range.is_some());
        assert!(object.status_range.is_none());
        assert!(object.description_range.is_none());
        assert!(object.units_range.is_none());
        assert!(object.reference_range.is_none());
        assert!(object.index_range.is_none());
        assert!(object.augments_range.is_none());
        assert!(object.defval_range.is_none());
        assert!(
            lowered
                .diagnostics
                .iter()
                .any(|d| d.code == DiagCode::UnknownTypeSyntax)
        );
    }

    #[test]
    fn plain_type_assignment_has_no_absent_clause_ranges() {
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("type-assignment"),
                "type-assignment",
                Arc::from(&b""[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let range = document.empty_range(0).unwrap();
        let mut module = ast::Module::new(
            ast::Ident {
                name: "TEST-MIB".to_string(),
                span: range,
            },
            range,
        );
        module
            .body
            .push(ast::Definition::TypeAssignment(ast::TypeAssignmentDef {
                name: ast::Ident {
                    name: "TestType".to_string(),
                    span: range,
                },
                span: range,
                syntax: ast::TypeSyntax::OctetString { span: range },
            }));

        let lowered = lower(module, document, &DiagnosticConfig::verbose());
        let ir::Definition::TypeDef(type_def) = &lowered.definitions[0] else {
            panic!("expected type definition");
        };
        assert_eq!(type_def.range.source(), document.id());
        assert_eq!(type_def.syntax_range.source(), document.id());
        assert!(type_def.status_range.is_none());
        assert!(type_def.description_range.is_none());
        assert!(type_def.reference_range.is_none());
        assert!(type_def.display_hint_range.is_none());
    }

    #[test]
    fn revision_empty_description_uses_dedicated_diagnostic() {
        let mut sources = SourceSet::new();
        let source_id = sources
            .insert(
                SourceOrigin::memory("revision-description"),
                "revision-description",
                Arc::from(&b""[..]),
            )
            .unwrap();
        let document = sources.get(source_id).unwrap();
        let range = document.empty_range(0).unwrap();
        let mut module = ast::Module::new(
            ast::Ident {
                name: "TEST-MIB".to_string(),
                span: range,
            },
            range,
        );
        module
            .body
            .push(ast::Definition::ModuleIdentity(ast::ModuleIdentityDef {
                name: ast::Ident {
                    name: "testMIB".to_string(),
                    span: range,
                },
                span: range,
                last_updated: ast::QuotedString {
                    value: "200301090000Z".to_string(),
                    span: range,
                },
                organization: ast::QuotedString {
                    value: "Test Org".to_string(),
                    span: range,
                },
                contact_info: ast::QuotedString {
                    value: "Test Contact".to_string(),
                    span: range,
                },
                description: ast::QuotedString {
                    value: "Test module".to_string(),
                    span: range,
                },
                revisions: vec![ast::RevisionClause {
                    date: ast::QuotedString {
                        value: "200301090000Z".to_string(),
                        span: range,
                    },
                    description: ast::QuotedString {
                        value: "".to_string(),
                        span: range,
                    },
                    span: range,
                }],
                oid: ast::OidAssignment {
                    components: vec![ast::OidComponent::Number {
                        value: 1,
                        span: range,
                    }],
                    span: range,
                },
            }));

        let cfg = DiagnosticConfig::verbose();
        let lowered = lower(module, document, &cfg);

        let diagnostic = lowered
            .diagnostics
            .iter()
            .find(|d| d.message == "\"testMIB\": empty REVISION DESCRIPTION clause")
            .expect("expected empty REVISION DESCRIPTION diagnostic");
        assert_eq!(diagnostic.code, DiagCode::EmptyRevisionDescription);
    }
}

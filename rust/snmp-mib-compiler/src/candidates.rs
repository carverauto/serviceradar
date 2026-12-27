//! Turns a resolved `mib-rs` model into names that compete for the catalog.

use crate::closure::Closure;
use crate::detail::{Detail, ModuleDetail};
use crate::library::{Library, ModuleId};
use crate::manifest::PackClass;
use crate::parsed::line_of;
use mib_rs::compile::token::{SyntaxKind, tokenize};
use mib_rs::mib::{NamedValue, Notification, Object};
use mib_rs::raw::NodeId;
use mib_rs::{Access, Mib, SourceOrigin, SourceRange, SourceSet};
use snmp_mib::{Definition, Kind, MAX_OID_LEN, Severity};
use std::cmp::Reverse;
use std::collections::HashSet;
use std::sync::Arc;

pub(crate) const ENTERPRISES: [u32; 6] = [1, 3, 6, 1, 4, 1];

/// Decides which name of an OID wins. The smallest rank wins.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct Rank {
    /// A name that only labels a step inside another OID, as in `{ enterprises acme(9) 1 }`.
    label_only: bool,
    source: SourceRank,
    /// Position of the pack in the manifest.
    pack: usize,
    revision: Reverse<Arc<str>>,
    /// Objects and notifications say more about an OID than a plain name.
    plain: bool,
    name: Arc<str>,
    /// Whether the name belongs to another module.
    foreign: bool,
    /// The last definition of a repeated name gives its OID.
    line: Reverse<usize>,
}

impl Rank {
    pub fn name(&self) -> &Arc<str> {
        &self.name
    }

    pub fn is_plain(&self) -> bool {
        self.plain
    }

    pub fn is_foreign(&self) -> bool {
        self.foreign
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum SourceRank {
    Operator,
    Standard,
    EnterpriseOwner,
    OtherVendor,
}

/// One name for one OID.
#[derive(Debug)]
pub(crate) struct Candidate {
    pub rank: Rank,
    /// The module that writes the name.
    pub module: ModuleId,
    /// The module that the name belongs to. Only a label can belong to another one.
    pub of_module: Arc<str>,
    pub line: usize,
    pub oid: Vec<u32>,
    pub definition: Definition,
    pub detail: Detail,
    /// From the severity list, for a notification.
    pub severity: Option<Severity>,
}

/// What the modules of one pack define.
#[derive(Debug, Default)]
pub(crate) struct Extracted {
    pub candidates: Vec<Candidate>,
    pub modules: Vec<ModuleDetail>,
    named: HashSet<(ModuleId, Arc<str>)>,
}

impl Extracted {
    pub fn has_oid(&self, module: ModuleId, name: &Arc<str>) -> bool {
        self.named.contains(&(module, name.clone()))
    }
}

/// `own` holds the modules to extract, by name.
pub(crate) fn extract(library: &Library, own: &Closure, mib: &Mib) -> Extracted {
    let tables = nodes_of(mib, |object| object.declared_kind() == mib_rs::Kind::Table);
    let rows = nodes_of(mib, |object| match object.declared_kind() {
        mib_rs::Kind::Scalar => is_row_below(object, &tables),
        kind => kind == mib_rs::Kind::Row,
    });
    let mut extractor = Extractor {
        library,
        own,
        mib,
        rows,
        tables,
        extracted: Extracted::default(),
    };
    for object in mib.objects() {
        extractor.object(object);
    }
    for notification in mib.notifications() {
        extractor.notification(notification);
    }
    macro_rules! conformance {
        ($($list:ident => $kind:literal),*) => {$(
            for item in mib.$list() {
                let oid = item.node().map(|node| node.oid().to_vec());
                let place = Place::new(item.module(), item.name(), oid, item.range());
                let detail = Detail::new($kind, item.status(), item.description(), item.reference());
                extractor.plain(place, detail);
            }
        )*};
    }
    conformance!(groups => "group", compliances => "compliance", capabilities => "capabilities");
    for module in mib.modules() {
        extractor.identities(module);
    }
    // Readers ask the catalog of the import-only packs after this one, so a label here
    // would hide a definition there.
    if !library.has_import_only_pack() {
        extractor.labels();
    }
    extractor.extracted
}

struct Extractor<'a> {
    library: &'a Library<'a>,
    own: &'a Closure,
    mib: &'a Mib,
    tables: HashSet<NodeId>,
    rows: HashSet<NodeId>,
    extracted: Extracted,
}

impl Extractor<'_> {
    fn object(&mut self, object: Object<'_>) {
        // `mib-rs` looks for the table and the row only in the module of the object.
        let is_column = above(object).is_some_and(|above| self.rows.contains(&above));
        let declared = match object.declared_kind() {
            mib_rs::Kind::Scalar if is_column => mib_rs::Kind::Column,
            mib_rs::Kind::Scalar if is_row_below(object, &self.tables) => mib_rs::Kind::Row,
            declared => declared,
        };
        let kind = match declared {
            mib_rs::Kind::Table => Kind::Table,
            mib_rs::Kind::Row => Kind::Row,
            mib_rs::Kind::Column => Kind::Column,
            _ => Kind::Scalar,
        };
        let detail = Detail::new(
            declared,
            object.status(),
            object.description(),
            object.reference(),
        )
        .with_object(
            object.access(),
            self.written_syntax(object),
            object.index().map(|index| index.name().to_string()),
        );
        let oid = object.node().map(|node| node.oid().to_vec());
        let place = Place::new(object.module(), object.name(), oid, object.range());
        self.add(place, kind, detail, |definition| {
            let definition = definition
                .with_display_hint(object.effective_display_hint())
                .with_units(object.units());
            match (object.effective_enums(), object.effective_bits()) {
                ([], bits) => definition.with_bits(labels(bits)),
                (values, _) => definition.with_enumeration(labels(values)),
            }
        });
    }

    fn notification(&mut self, notification: Notification<'_>) {
        let detail = Detail::new(
            mib_rs::Kind::Notification,
            notification.status(),
            notification.description(),
            notification.reference(),
        );
        let objects = notification.objects().filter_map(|object| {
            let oid = object.node()?.oid().to_vec();
            usable(&oid).then(|| (object.name().into(), oid))
        });
        let objects = objects.collect();
        let place = Place::new(
            notification.module(),
            notification.name(),
            notification.node().map(|node| node.oid().to_vec()),
            notification.range(),
        );
        self.add(place, Kind::Notification, detail, |definition| {
            definition.with_objects(objects)
        });
    }

    fn identities(&mut self, module: mib_rs::Module<'_>) {
        let Some(&id) = self.own.get(module.name()) else {
            return;
        };
        let detail = ModuleDetail::new(self.library, id, module);
        self.extracted.modules.push(detail);
        for identity in module.identities() {
            use mib_rs::ModuleIdentityKind::{ModuleIdentity, ObjectIdentifier, ObjectIdentity};
            let kind = match identity.kind() {
                ModuleIdentity => mib_rs::Kind::ModuleIdentity,
                ObjectIdentity => mib_rs::Kind::ObjectIdentity,
                ObjectIdentifier => mib_rs::Kind::Node,
            };
            let detail = Detail::new(
                kind,
                identity.status().unwrap_or_default(),
                identity.description(),
                identity.reference(),
            );
            let oid = Some(identity.oid().to_vec());
            let range = Some(identity.range());
            self.plain(
                Place::new(Some(module), identity.name(), oid, range),
                detail,
            );
        }
    }

    /// Names that only occur inside the OID of another definition. All of them compete, so
    /// the ones that lose are reported.
    fn labels(&mut self) {
        let mib = self.mib;
        // The resolver does not promise an order, and equal ranks go by order.
        let mut labels: Vec<_> = mib.oid_labels().iter().collect();
        labels.sort_by_key(|label| mib.module_by_id(label.module).name());
        for label in labels {
            let module = mib.module_by_id(label.module);
            let oid = mib.node_by_id(label.node).oid().to_vec();
            let place = Place {
                // The roots of the tree are not written anywhere, but they are not labels.
                label_only: label.range.is_some(),
                of_module: label.of_module.as_deref(),
                ..Place::new(Some(module), &label.name, Some(oid), label.range)
            };
            self.plain(place, Detail::new(mib_rs::Kind::Node, "", "", ""));
        }
    }

    fn plain(&mut self, place: Place<'_>, detail: Detail) {
        self.add(place, Kind::Node, detail, |definition| definition);
    }

    /// Adds one name, unless it belongs to an imported module or has no OID.
    fn add(
        &mut self,
        place: Place<'_>,
        kind: Kind,
        detail: Detail,
        complete: impl FnOnce(Definition) -> Definition,
    ) {
        let own = place.module.and_then(|module| self.own.get(module.name()));
        let (Some(&id), Some(oid)) = (own, place.oid.filter(|oid| usable(oid))) else {
            return;
        };
        let module = &self.library.modules[id];
        let line = place
            .range
            .and_then(|range| Some(line_of(self.mib.source(range.source())?, range)))
            .map_or(module.parsed.line, |line| module.parsed.file_line(line));
        let name: Arc<str> = place.name.into();
        let rank = Rank {
            label_only: place.label_only,
            source: source_rank(self.library, module.pack, &oid),
            pack: module.pack,
            revision: Reverse(module.parsed.revision.clone()),
            plain: !detail.is_object_or_notification(),
            name: name.clone(),
            foreign: place.of_module.is_some(),
            line: Reverse(line),
        };
        if place.of_module.is_none() {
            self.extracted.named.insert((id, name.clone()));
        }
        let of_module = place
            .of_module
            .map_or_else(|| module.parsed.name.clone(), Arc::from);
        self.extracted.candidates.push(Candidate {
            rank,
            module: id,
            of_module: of_module.clone(),
            line,
            oid: oid.clone(),
            definition: complete(Definition::new(
                oid,
                name,
                of_module,
                self.library.pack_name(module.pack).clone(),
                kind,
            )),
            detail,
            severity: None,
        });
    }

    /// The `SYNTAX` clause as written, on one line and without its comments.
    fn written_syntax(&self, object: Object<'_>) -> String {
        let range = self.mib.raw().object(object.id()).syntax_range();
        let text = range.and_then(|range| self.mib.source(range.source())?.slice(range).ok());
        let mut sources = SourceSet::new();
        let text = text.unwrap_or_default().into();
        let id = sources.insert(SourceOrigin::memory("SYNTAX"), "SYNTAX", text);
        let Some(document) = id.ok().and_then(|id| sources.get(id)) else {
            return String::new();
        };
        let mut syntax = String::new();
        let mut end = 0;
        for token in tokenize(document).0 {
            let range = token.span.byte_range();
            if token.kind == SyntaxKind::Comment {
                continue;
            }
            if range.start > end && !range.is_empty() {
                syntax.push(' ');
            }
            end = range.end;
            syntax += &String::from_utf8_lossy(&document.bytes()[range]);
        }
        let words: Vec<&str> = syntax.split_whitespace().collect();
        words.join(" ")
    }
}

/// Where `mib-rs` found a name.
struct Place<'a> {
    module: Option<mib_rs::Module<'a>>,
    name: &'a str,
    oid: Option<Vec<u32>>,
    range: Option<SourceRange>,
    label_only: bool,
    /// The module that the name belongs to, when another one writes it as `Module.name`.
    of_module: Option<&'a str>,
}

impl<'a> Place<'a> {
    fn new(
        module: Option<mib_rs::Module<'a>>,
        name: &'a str,
        oid: Option<Vec<u32>>,
        range: Option<SourceRange>,
    ) -> Self {
        Self {
            module,
            name,
            oid,
            range,
            label_only: false,
            of_module: None,
        }
    }
}

fn above(object: Object<'_>) -> Option<NodeId> {
    Some(object.node()?.parent()?.id())
}

/// Objects of several modules can share a node, so all of them are asked.
fn nodes_of(mib: &Mib, is_kind: impl Fn(Object<'_>) -> bool) -> HashSet<NodeId> {
    let objects = mib.objects().filter(|object| is_kind(*object));
    objects
        .filter_map(|object| Some(object.node()?.id()))
        .collect()
}

/// Whether a scalar is the row of a table in another module. A SEQUENCE is no type that an
/// object can have, so an object with a type is not a row.
fn is_row_below(object: Object<'_>, tables: &HashSet<NodeId>) -> bool {
    object.access() == Access::NotAccessible
        && object.ty().is_none()
        && above(object).is_some_and(|above| tables.contains(&above))
}

fn usable(oid: &[u32]) -> bool {
    (1..=MAX_OID_LEN).contains(&oid.len())
}

fn labels(values: &[NamedValue]) -> Vec<(i64, Arc<str>)> {
    values
        .iter()
        .map(|value| (value.value, value.label.as_str().into()))
        .collect()
}

fn source_rank(library: &Library, pack: usize, oid: &[u32]) -> SourceRank {
    let pack = library.pack(pack);
    let enterprise = oid.strip_prefix(&ENTERPRISES).and_then(|rest| rest.first());
    match pack.class {
        PackClass::Operator => SourceRank::Operator,
        PackClass::Standard => SourceRank::Standard,
        PackClass::Vendor if enterprise.is_some_and(|n| pack.enterprises.contains(n)) => {
            SourceRank::EnterpriseOwner
        }
        PackClass::Vendor => SourceRank::OtherVendor,
    }
}

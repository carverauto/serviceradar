#[cfg(panic = "abort")]
compile_error!("snmp_mib_nif requires panic=unwind to contain native panics");

use rustler::{Binary, NifMap, Resource, ResourceArc};
use snmp_mib::{Catalog, Entry, Kind, MAX_OID_LEN};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;

struct CatalogResource(Catalog);

#[rustler::resource_impl]
impl Resource for CatalogResource {}

#[derive(Debug, Clone, PartialEq, Eq, NifMap)]
struct LookupResult {
    oid: String,
    name: String,
    module: String,
    pack: String,
    kind: String,
    severity: Option<String>,
    display_hint: Option<String>,
    units: Option<String>,
    exact: bool,
    instance: Vec<u32>,
    is_bits: bool,
    enumerations: Vec<(i64, String)>,
    objects: Vec<(String, String)>,
}

#[derive(Debug, Clone, PartialEq, Eq, NifMap)]
struct CatalogStats {
    entry_count: usize,
    byte_len: usize,
}

fn contained<T>(f: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(result) => result,
        Err(_) => Err("snmp_mib_nif panicked".to_string()),
    }
}

fn kind_name(kind: Kind) -> &'static str {
    match kind {
        Kind::Node => "node",
        Kind::Scalar => "scalar",
        Kind::Table => "table",
        Kind::Row => "row",
        Kind::Column => "column",
        Kind::Notification => "notification",
        Kind::Enterprise => "enterprise",
    }
}

fn format_oid(arcs: impl IntoIterator<Item = u32>) -> String {
    let mut out = String::new();
    for (idx, arc) in arcs.into_iter().enumerate() {
        if idx > 0 {
            out.push('.');
        }
        use std::fmt::Write;
        let _ = write!(&mut out, "{arc}");
    }
    out
}

fn parse_oid(raw: &str) -> Result<Vec<u32>, String> {
    let trimmed = raw.trim();
    let stripped = trimmed.strip_prefix('.').unwrap_or(trimmed);
    if stripped.is_empty() {
        return Err("oid must not be empty".to_string());
    }

    let mut arcs = Vec::new();
    for part in stripped.split('.') {
        if part.is_empty() {
            return Err(format!("invalid oid {raw:?}: empty arc"));
        }
        if !part.bytes().all(|b| b.is_ascii_digit()) {
            return Err(format!("invalid oid {raw:?}: non-numeric arc {part:?}"));
        }
        let arc = part
            .parse::<u32>()
            .map_err(|_| format!("invalid oid {raw:?}: arc {part:?} overflows u32"))?;
        arcs.push(arc);
        if arcs.len() > MAX_OID_LEN {
            return Err(format!(
                "invalid oid {raw:?}: exceeds maximum length of {MAX_OID_LEN} arcs"
            ));
        }
    }

    Ok(arcs)
}

fn entry_to_lookup_result(entry: Entry<'_>, instance: &[u32]) -> LookupResult {
    let (is_bits, enumerations) = match entry.enumeration() {
        Some(en) => (
            en.is_bits(),
            en.iter().map(|(v, label)| (v, label.to_string())).collect(),
        ),
        None => (false, Vec::new()),
    };

    let objects = entry
        .objects()
        .map(|obj| (obj.name().to_string(), format_oid(obj.oid())))
        .collect();

    LookupResult {
        oid: format_oid(entry.oid()),
        name: entry.name().to_string(),
        module: entry.module().to_string(),
        pack: entry.pack().to_string(),
        kind: kind_name(entry.kind()).to_string(),
        severity: entry.severity().map(|s| s.name().to_string()),
        display_hint: entry.display_hint().map(str::to_string),
        units: entry.units().map(str::to_string),
        exact: instance.is_empty(),
        instance: instance.to_vec(),
        is_bits,
        enumerations,
        objects,
    }
}

fn lookup_impl(catalog: &Catalog, oid_str: &str) -> Result<Option<LookupResult>, String> {
    let arcs = parse_oid(oid_str)?;
    Ok(catalog
        .longest_prefix(&arcs)
        .map(|(entry, rest)| entry_to_lookup_result(entry, rest)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn load_catalog(bytes: Binary<'_>) -> Result<ResourceArc<CatalogResource>, String> {
    contained(|| {
        let catalog = Catalog::from_bytes(bytes.as_slice()).map_err(|err| err.to_string())?;
        Ok(ResourceArc::new(CatalogResource(catalog)))
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn load_catalog_file(path: String) -> Result<ResourceArc<CatalogResource>, String> {
    contained(|| {
        let catalog = Catalog::open(Path::new(&path)).map_err(|err| err.to_string())?;
        Ok(ResourceArc::new(CatalogResource(catalog)))
    })
}

#[rustler::nif]
fn lookup_oid(
    catalog: ResourceArc<CatalogResource>,
    oid_str: String,
) -> Result<Option<LookupResult>, String> {
    contained(|| lookup_impl(&catalog.0, &oid_str))
}

#[rustler::nif]
fn stats(catalog: ResourceArc<CatalogResource>) -> Result<CatalogStats, String> {
    contained(|| {
        Ok(CatalogStats {
            entry_count: catalog.0.len(),
            byte_len: catalog.0.as_bytes().len(),
        })
    })
}

rustler::init!("Elixir.ServiceRadar.SNMP.MibCatalogNif");

#[cfg(test)]
mod tests {
    use super::*;
    use snmp_mib::{Definition, Severity, write_catalog};

    fn synthetic_catalog() -> Catalog {
        let defs = vec![
            Definition::new(
                vec![1, 3, 6, 1, 2, 1, 2, 2, 1, 1],
                "ifIndex",
                "SYNTH-IF-MIB",
                "standard",
                Kind::Column,
            ),
            Definition::new(
                vec![1, 3, 6, 1, 2, 1, 2, 2, 1, 8],
                "ifOperStatus",
                "SYNTH-IF-MIB",
                "standard",
                Kind::Column,
            )
            .with_enumeration(vec![(1, "up".into()), (2, "down".into())]),
            Definition::new(
                vec![1, 3, 6, 1, 6, 3, 1, 1, 5, 3],
                "linkDown",
                "SYNTH-IF-MIB",
                "standard",
                Kind::Notification,
            )
            .with_severity(Some(Severity::High))
            .with_objects(vec![(
                "ifOperStatus".into(),
                vec![1, 3, 6, 1, 2, 1, 2, 2, 1, 8],
            )]),
        ];
        let bytes = write_catalog(&defs).expect("write synthetic catalog");
        Catalog::from_bytes(&bytes).expect("open synthetic catalog")
    }

    #[test]
    fn parses_valid_and_rejects_invalid_oids() {
        assert_eq!(parse_oid("1.3.6.1").unwrap(), vec![1, 3, 6, 1]);
        assert_eq!(parse_oid(".1.3.6.1").unwrap(), vec![1, 3, 6, 1]);
        assert!(parse_oid("").is_err());
        assert!(parse_oid("1.2..3").is_err());
        assert!(parse_oid("1.abc.3").is_err());
        assert!(parse_oid("1.99999999999999").is_err());
        let too_long = vec!["1"; MAX_OID_LEN + 1].join(".");
        assert!(parse_oid(&too_long).is_err());
    }

    #[test]
    fn exact_and_longest_prefix_lookup() {
        let cat = synthetic_catalog();
        assert_eq!(cat.len(), 3);

        let trap = lookup_impl(&cat, "1.3.6.1.6.3.1.1.5.3").unwrap().unwrap();
        assert!(trap.exact);
        assert!(trap.instance.is_empty());
        assert_eq!(trap.name, "linkDown");
        assert_eq!(trap.module, "SYNTH-IF-MIB");
        assert_eq!(trap.kind, "notification");
        assert_eq!(trap.severity.as_deref(), Some("high"));
        assert_eq!(
            trap.objects,
            vec![(
                "ifOperStatus".to_string(),
                "1.3.6.1.2.1.2.2.1.8".to_string()
            )]
        );

        let col = lookup_impl(&cat, ".1.3.6.1.2.1.2.2.1.8.7")
            .unwrap()
            .unwrap();
        assert!(!col.exact);
        assert_eq!(col.instance, vec![7]);
        assert_eq!(col.name, "ifOperStatus");
        assert_eq!(col.enumerations, vec![(1, "up".into()), (2, "down".into())]);

        assert!(lookup_impl(&cat, "1.999.1").unwrap().is_none());
    }

    #[test]
    fn rejects_corrupt_catalog_bytes() {
        assert!(Catalog::from_bytes(b"not-a-catalog").is_err());
    }
}

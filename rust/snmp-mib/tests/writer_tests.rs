use crate::fixtures::{LEVEL, definitions};
use snmp_mib::{Catalog, CatalogErrorKind, Definition, Kind, MAX_OID_LEN, write_catalog};

#[test]
fn the_order_of_definitions_does_not_change_the_file() {
    let mut reversed = definitions();
    reversed.reverse();

    assert_eq!(
        write_catalog(&definitions()).unwrap(),
        write_catalog(&reversed).unwrap()
    );
}

#[test]
fn two_names_for_one_oid_are_refused() {
    let mut twice = definitions();
    twice.push(Definition::new(
        LEVEL.to_vec(),
        "again",
        "OTHER-MIB",
        "other",
        Kind::Node,
    ));

    let error = write_catalog(&twice).unwrap_err();
    assert_eq!(
        error.kind(),
        &CatalogErrorKind::DuplicateOid("again".into())
    );
}

#[test]
fn a_definition_without_a_usable_oid_is_refused() {
    for oid in [vec![], vec![1; MAX_OID_LEN + 1]] {
        let definition = Definition::new(oid, "lost", "ACME-TANK-MIB", "acme", Kind::Node);
        let error = write_catalog(&[definition]).unwrap_err();
        assert_eq!(
            error.kind(),
            &CatalogErrorKind::InvalidDefinition("lost".into())
        );
    }
}

#[test]
fn an_empty_catalog_can_be_searched() {
    let catalog = Catalog::from_bytes(&write_catalog(&[]).unwrap()).unwrap();

    assert!(catalog.is_empty());
    assert!(catalog.longest_prefix(&LEVEL).is_none());
}

use proptest::prelude::*;
use snmp_mib::{Catalog, Definition, Kind, write_catalog};
use std::collections::BTreeMap;

/// Few different numbers, so that OIDs share prefixes, but of every encoded length.
fn number() -> impl Strategy<Value = u32> {
    prop::sample::select(vec![0, 1, 127, 128, 16_384, 2_097_152, u32::MAX])
}

fn oid() -> impl Strategy<Value = Vec<u32>> {
    prop::collection::vec(number(), 1..6)
}

proptest! {
    #[test]
    fn lookups_agree_with_a_search_of_every_prefix(
        names in prop::collection::btree_map(oid(), "[a-z]{1,8}", 0..60),
        wanted in prop::collection::vec(oid(), 1..40),
    ) {
        let definitions: Vec<_> = names
            .iter()
            .map(|(oid, name)| {
                Definition::new(oid.clone(), name.as_str(), "ACME-MIB", "acme", Kind::Node)
            })
            .collect();
        let catalog = Catalog::from_bytes(&write_catalog(&definitions).unwrap()).unwrap();

        prop_assert_eq!(catalog.len(), names.len());
        for oid in names.keys().chain(&wanted) {
            prop_assert_eq!(
                catalog.get(oid).map(|entry| entry.name()),
                names.get(oid).map(String::as_str)
            );
            let found = catalog.longest_prefix(oid);
            prop_assert_eq!(
                found.map(|(entry, rest)| (entry.name(), rest)),
                longest_prefix(&names, oid)
            );
        }
    }
}

fn longest_prefix<'a>(
    names: &'a BTreeMap<Vec<u32>, String>,
    oid: &'a [u32],
) -> Option<(&'a str, &'a [u32])> {
    (1..=oid.len())
        .rev()
        .find_map(|len| Some((names.get(&oid[..len])?.as_str(), &oid[len..])))
}

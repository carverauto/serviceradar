use crate::fixtures::{ELSEWHERE, FLAGS, LEVEL, PRODUCTS, TANK_LOW, definitions};
use snmp_mib::{Catalog, Kind, Severity, write_catalog};

fn catalog() -> Catalog {
    Catalog::from_bytes(&write_catalog(&definitions()).unwrap()).unwrap()
}

#[test]
fn a_column_keeps_its_name_labels_hint_and_units() {
    let catalog = catalog();
    let level = catalog.get(&LEVEL).unwrap();

    assert_eq!(level.oid().collect::<Vec<_>>(), LEVEL);
    assert_eq!(level.name(), "tankLevel");
    assert_eq!(level.module(), "ACME-TANK-MIB");
    assert_eq!(level.pack(), "acme");
    assert_eq!(level.kind(), Kind::Column);
    assert_eq!(level.display_hint(), Some("d-1"));
    assert_eq!(level.units(), Some("litres"));
    assert_eq!(level.severity(), None);
    assert_eq!(level.objects().len(), 0);

    let labels = level.enumeration().unwrap();
    assert!(!labels.is_bits());
    assert_eq!(
        labels.iter().collect::<Vec<_>>(),
        [(-1, "unknown"), (2, "full")]
    );
    assert_eq!(labels.label(-1), Some("unknown"));
    assert_eq!(labels.label(3), None);
}

#[test]
fn bit_labels_are_marked_as_positions() {
    let catalog = catalog();
    let flags = catalog.get(&FLAGS).unwrap().enumeration().unwrap();

    assert!(flags.is_bits());
    assert_eq!(flags.label(9), Some("heated"));
}

#[test]
fn a_notification_keeps_its_severity_and_the_oid_of_every_object() {
    let catalog = catalog();
    let low = catalog.get(&TANK_LOW).unwrap();

    assert_eq!(low.kind(), Kind::Notification);
    assert_eq!(low.severity(), Some(Severity::High));
    let objects: Vec<_> = low
        .objects()
        .map(|object| (object.name(), object.oid().collect::<Vec<_>>()))
        .collect();
    assert_eq!(
        objects,
        [
            ("tankLevel", LEVEL.to_vec()),
            ("otherObject", ELSEWHERE.to_vec())
        ]
    );
    // An object that is only referred to is not an entry.
    assert!(catalog.get(&ELSEWHERE).is_none());
}

#[test]
fn a_plain_node_and_an_enterprise_have_names() {
    let catalog = catalog();

    let products = catalog.get(&PRODUCTS).unwrap();
    assert_eq!(
        (products.name(), products.kind()),
        ("acmeProducts", Kind::Node)
    );
    let enterprise = catalog.get(&PRODUCTS[..7]).unwrap();
    assert_eq!(
        (enterprise.name(), enterprise.module(), enterprise.kind()),
        ("Acme Tanks", "", Kind::Enterprise)
    );
}

#[test]
fn an_unknown_oid_falls_back_to_the_longest_known_prefix() {
    let catalog = catalog();

    let instance = [LEVEL.as_slice(), &[5, 6]].concat();
    assert!(catalog.get(&instance).is_none());
    let (entry, rest) = catalog.longest_prefix(&instance).unwrap();
    assert_eq!((entry.name(), rest), ("tankLevel", [5, 6].as_slice()));

    // 1.3.6.1.4.1.99999.3 has no name, but its enterprise has.
    let (entry, rest) = catalog
        .longest_prefix(&[1, 3, 6, 1, 4, 1, 99999, 3])
        .unwrap();
    assert_eq!((entry.name(), rest), ("Acme Tanks", [3].as_slice()));

    assert!(catalog.longest_prefix(&[1, 3, 6, 1, 4, 1, 99998]).is_none());
    assert!(catalog.longest_prefix(&[]).is_none());
}

#[test]
fn an_oid_with_too_many_numbers_still_finds_its_prefix() {
    let mut long = LEVEL.to_vec();
    long.resize(200, u32::MAX);
    let catalog = catalog();

    assert!(catalog.get(&long).is_none());
    let (entry, rest) = catalog.longest_prefix(&long).unwrap();
    assert_eq!((entry.name(), rest.len()), ("tankLevel", 190));
}

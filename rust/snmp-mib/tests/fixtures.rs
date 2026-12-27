//! An invented module below an invented enterprise number.

use snmp_mib::{Definition, Kind, Severity};

pub const PRODUCTS: [u32; 8] = [1, 3, 6, 1, 4, 1, 99999, 1];
pub const LEVEL: [u32; 10] = [1, 3, 6, 1, 4, 1, 99999, 2, 1, 300];
pub const FLAGS: [u32; 10] = [1, 3, 6, 1, 4, 1, 99999, 2, 1, 4];
pub const TANK_LOW: [u32; 9] = [1, 3, 6, 1, 4, 1, 99999, 0, 7];
/// Not in the catalog itself.
pub const ELSEWHERE: [u32; 9] = [1, 3, 6, 1, 2, 1, 99, 1, 1];

fn acme(oid: &[u32], name: &str, kind: Kind) -> Definition {
    Definition::new(oid.to_vec(), name, "ACME-TANK-MIB", "acme", kind)
}

pub fn definitions() -> Vec<Definition> {
    vec![
        acme(&PRODUCTS, "acmeProducts", Kind::Node),
        acme(&LEVEL, "tankLevel", Kind::Column)
            .with_display_hint("d-1")
            .with_units("litres")
            .with_enumeration(vec![
                (2, "full".into()),
                (-1, "unknown".into()),
                (2, "brimming".into()),
            ]),
        acme(&FLAGS, "tankFlags", Kind::Scalar)
            .with_bits(vec![(0, "leaking".into()), (9, "heated".into())]),
        acme(&TANK_LOW, "tankLow", Kind::Notification)
            .with_severity(Some(Severity::High))
            .with_objects(vec![
                ("tankLevel".into(), LEVEL.to_vec()),
                ("otherObject".into(), ELSEWHERE.to_vec()),
            ]),
        Definition::new(
            vec![1, 3, 6, 1, 4, 1, 99999],
            "Acme Tanks",
            "",
            "",
            Kind::Enterprise,
        ),
    ]
}

use crate::fixtures::definitions;
use proptest::prelude::*;
use snmp_mib::{Catalog, CatalogErrorKind, Definition, Kind, write_catalog};

fn file() -> Vec<u8> {
    write_catalog(&definitions()).unwrap()
}

/// Reads everything that a catalog can return.
fn walk(catalog: &Catalog) {
    for entry in catalog.iter() {
        let oid: Vec<u32> = entry.oid().collect();
        assert_eq!(catalog.get(&oid).unwrap().name(), entry.name());
        let texts = [entry.module(), entry.pack()];
        let labels = entry.enumeration().map(|labels| labels.iter().count());
        let objects: usize = entry.objects().map(|object| object.oid().count()).sum();
        std::hint::black_box((texts, entry.display_hint(), entry.units(), labels, objects));
    }
}

#[test]
fn a_file_that_was_cut_short_or_extended_is_refused() {
    let file = file();
    for len in 0..file.len() {
        assert!(Catalog::from_bytes(&file[..len]).is_err(), "length {len}");
    }
    let extended = [file.as_slice(), &[0; 8]].concat();
    assert!(Catalog::from_bytes(&extended).is_err());
}

#[test]
fn another_file_type_and_another_version_have_their_own_errors() {
    let mut other = file();
    other[0] ^= 1;
    assert_eq!(
        Catalog::from_bytes(&other).unwrap_err().kind(),
        &CatalogErrorKind::NotACatalog
    );

    let mut newer = file();
    newer[4] = 2;
    // Another version can have another length and a shorter header.
    for len in [newer.len(), newer.len() - 1, 8] {
        assert_eq!(
            Catalog::from_bytes(&newer[..len]).unwrap_err().kind(),
            &CatalogErrorKind::UnsupportedVersion(2)
        );
    }
    let json = "[]".repeat(500) + " ";
    for (text, kind) in [
        (json.as_str(), CatalogErrorKind::NotACatalog),
        ("[]", CatalogErrorKind::NotACatalog),
        // These can be the start of a catalog.
        ("SR", CatalogErrorKind::Damaged("the file is cut short")),
        ("", CatalogErrorKind::Damaged("the file is cut short")),
    ] {
        let error = Catalog::from_bytes(text.as_bytes()).unwrap_err();
        assert_eq!(error.kind(), &kind, "{text:?}");
    }
}

/// Memory for a terabyte would end the process that opens the file.
#[test]
fn a_huge_wrong_file_is_refused_by_its_header() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("catalog");
    for (start, kind) in [
        (b"[{}]".to_vec(), CatalogErrorKind::NotACatalog),
        (
            file(),
            CatalogErrorKind::Damaged("the length does not match the header"),
        ),
    ] {
        std::fs::write(&path, start).unwrap();
        let huge = std::fs::File::options().write(true).open(&path).unwrap();
        huge.set_len(1 << 40).unwrap();
        assert_eq!(Catalog::open(&path).unwrap_err().kind(), &kind);
    }
}

/// Without this check a lookup of an unknown OID in a full table never ends.
#[test]
fn a_hash_table_without_an_empty_slot_is_refused() {
    let mut full = file();
    let slots = u32::from_le_bytes(full[8..12].try_into().unwrap()) as usize;
    for slot in full[64..][..slots * 4].as_chunks_mut::<4>().0 {
        if *slot == [0; 4] {
            *slot = 1_u32.to_le_bytes();
        }
    }
    let error = Catalog::from_bytes(&full).unwrap_err();
    assert_eq!(
        error.kind(),
        &CatalogErrorKind::Damaged("the hash table is wrong")
    );
}

/// Only string 0 is empty, so an empty string where a name is expected means damage.
#[test]
fn an_empty_string_other_than_the_first_is_refused() {
    let definition = Definition::new(vec![1, 3, 6, 1, 4, 1, 99999], "a", "b", "c", Kind::Node);
    let mut file = write_catalog(&[definition]).unwrap();
    // The strings are "", "a", "b" and "c", which end at 0, 1, 2 and 3.
    let ends: Vec<u8> = [0_u32, 1, 2, 3]
        .iter()
        .flat_map(|end| end.to_le_bytes())
        .collect();
    let found: Vec<usize> = (0..file.len() - ends.len())
        .filter(|&at| at % 4 == 0 && file[at..].starts_with(&ends))
        .collect();
    let [at] = found[..] else {
        panic!("the string ends are not found once: {found:?}");
    };
    file[at + 4..at + 8].copy_from_slice(&0_u32.to_le_bytes());

    let error = Catalog::from_bytes(&file).unwrap_err();
    assert_eq!(
        error.kind(),
        &CatalogErrorKind::Damaged("string positions are wrong")
    );
}

#[test]
fn a_file_on_disk_is_opened_and_a_missing_one_is_reported() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("catalog");
    std::fs::write(&path, file()).unwrap();
    assert_eq!(Catalog::open(&path).unwrap().as_bytes(), file());

    let error = Catalog::open(&dir.path().join("missing")).unwrap_err();
    assert!(matches!(error.kind(), CatalogErrorKind::Io(_)));
}

proptest! {
    #[test]
    fn changed_bytes_are_refused_or_harmless(
        changes in prop::collection::vec((any::<prop::sample::Index>(), any::<u8>()), 1..4)
    ) {
        let mut file = file();
        for (at, byte) in changes {
            let at = at.index(file.len());
            file[at] = byte;
        }
        if let Ok(catalog) = Catalog::from_bytes(&file) {
            walk(&catalog);
        }
    }

    /// Small numbers reach deeper checks than random bytes do.
    #[test]
    fn changed_words_are_refused_or_harmless(
        at in any::<prop::sample::Index>(),
        word in 0_u32..64,
    ) {
        let mut file = file();
        let at = at.index(file.len() / 4) * 4;
        file[at..at + 4].copy_from_slice(&word.to_le_bytes());
        if let Ok(catalog) = Catalog::from_bytes(&file) {
            walk(&catalog);
        }
    }
}

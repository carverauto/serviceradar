use crate::definition::Definition;
use crate::format::{self, Counts, Layout};
use crate::key::{self, Key, MAX_OID_LEN};
use crate::{CatalogError, CatalogErrorKind};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::hash::Hash;

type Values<'a> = Vec<(i64, &'a str)>;
type Objects<'a> = Vec<(&'a str, Vec<u8>)>;

/// Builds a catalog file. The order of `definitions` does not change the result.
///
/// Fails if two definitions have the same OID, because the caller has to choose which
/// name wins.
pub fn write_catalog(definitions: &[Definition]) -> Result<Vec<u8>, CatalogError> {
    let mut nodes = BTreeMap::new();
    for definition in definitions {
        if definition.name.is_empty() {
            return Err(invalid(&definition.name));
        }
        let key = encode(&definition.oid).ok_or_else(|| invalid(&definition.name))?;
        if nodes.insert(key, definition).is_some() {
            let name = definition.name.to_string();
            return Err(CatalogError::new(CatalogErrorKind::DuplicateOid(name)));
        }
    }

    let mut enumerations = BTreeSet::new();
    let mut object_lists = BTreeSet::new();
    let mut modules = BTreeSet::new();
    for definition in nodes.values() {
        modules.insert((&*definition.module, &*definition.pack));
        if !definition.values.is_empty() {
            enumerations.insert(values(definition));
        }
        if !definition.objects.is_empty() {
            object_lists.insert(objects(definition)?);
        }
    }

    let texts = nodes
        .values()
        .flat_map(|d| [&*d.name, &*d.display_hint, &*d.units])
        .chain(modules.iter().flat_map(|(module, pack)| [*module, *pack]))
        .chain(enumerations.iter().flatten().map(|(_, label)| *label))
        .chain(object_lists.iter().flatten().map(|(name, _)| *name));
    // The empty string sorts first, so it is string 0.
    let strings: BTreeSet<&str> = std::iter::once("").chain(texts).collect();
    let string_ids = numbered(strings.iter().copied())?;

    let mut keys = Vec::new();
    let mut key_starts = HashMap::new();
    let object_keys: BTreeSet<&[u8]> = object_lists
        .iter()
        .flatten()
        .map(|(_, key)| key.as_slice())
        .filter(|key| !nodes.contains_key(*key))
        .collect();
    for key in nodes.keys().map(Vec::as_slice).chain(object_keys) {
        key_starts.insert(key, to_u32(keys.len())?);
        keys.extend_from_slice(key);
    }

    let counts = Counts {
        slots: to_u32((nodes.len() * 2).next_power_of_two())?,
        nodes: to_u32(nodes.len())?,
        modules: to_u32(modules.len())?,
        enumerations: to_u32(enumerations.len())?,
        values: to_u32(enumerations.iter().map(Vec::len).sum())?,
        object_lists: to_u32(object_lists.len())?,
        objects: to_u32(object_lists.iter().map(Vec::len).sum())?,
        strings: to_u32(strings.len())?,
        key_bytes: to_u32(keys.len())?,
        string_bytes: to_u32(strings.iter().map(|text| text.len()).sum())?,
    };
    let layout = Layout::new(&counts).ok_or_else(too_large)?;

    let mut words = vec![format::MAGIC, format::VERSION];
    words.extend(counts.to_words());
    words.resize(format::HEADER_WORDS, 0);

    let mask = counts.slots - 1;
    let mut slots = vec![0; counts.slots as usize];
    for (key, number) in nodes.keys().zip(1..) {
        let mut slot = key::hash(key) & mask;
        while slots[slot as usize] != 0 {
            slot = (slot + 1) & mask;
        }
        slots[slot as usize] = number;
    }
    words.extend(slots);

    let module_ids = numbered(modules.iter().copied())?;
    let enumeration_ids = numbered(enumerations.iter())?;
    let object_list_ids = numbered(object_lists.iter())?;
    for (key, definition) in &nodes {
        let mut info = to_u32(key.len())?;
        info |= u32::from(definition.kind as u8) << format::KIND_SHIFT;
        let severity = definition.severity.map_or(0, |severity| severity as u8);
        info |= u32::from(severity) << format::SEVERITY_SHIFT;
        if definition.bits && !definition.values.is_empty() {
            info |= format::BITS_FLAG;
        }
        words.extend([
            key_starts[key.as_slice()],
            info,
            string_ids[&*definition.name],
            module_ids[&(&*definition.module, &*definition.pack)],
            string_ids[&*definition.display_hint],
            string_ids[&*definition.units],
            enumeration_ids
                .get(&values(definition))
                .map_or(0, |id| id + 1),
            object_list_ids
                .get(&objects(definition)?)
                .map_or(0, |id| id + 1),
        ]);
    }
    for (module, pack) in &modules {
        words.extend([string_ids[module], string_ids[pack]]);
    }
    words.extend(ends(enumerations.iter().map(Vec::len))?);
    for (value, label) in enumerations.iter().flatten() {
        words.extend([*value as u32, (*value >> 32) as u32, string_ids[label]]);
    }
    words.extend(ends(object_lists.iter().map(Vec::len))?);
    for (name, key) in object_lists.iter().flatten() {
        let start = key_starts[key.as_slice()];
        words.extend([start, to_u32(key.len())?, string_ids[name]]);
    }
    words.extend(ends(strings.iter().map(|text| text.len()))?);

    let mut file: Vec<u8> = words.into_iter().flat_map(u32::to_le_bytes).collect();
    file.extend(keys);
    file.extend(strings.iter().flat_map(|text| text.bytes()));
    file.resize(layout.file_len, 0);
    Ok(file)
}

fn encode(oid: &[u32]) -> Option<Vec<u8>> {
    (1..=MAX_OID_LEN)
        .contains(&oid.len())
        .then(|| Key::new(oid).prefix(oid.len()).0.to_vec())
}

fn values(definition: &Definition) -> Values<'_> {
    let mut values: Values = Vec::with_capacity(definition.values.len());
    values.extend(
        definition
            .values
            .iter()
            .map(|(value, label)| (*value, &**label)),
    );
    values.sort_by_key(|(value, _)| *value);
    values.dedup_by_key(|(value, _)| *value);
    values
}

fn objects(definition: &Definition) -> Result<Objects<'_>, CatalogError> {
    definition
        .objects
        .iter()
        .map(|(name, oid)| Ok((&**name, encode(oid).ok_or_else(|| invalid(name))?)))
        .collect()
}

fn numbered<T: Eq + Hash>(items: impl Iterator<Item = T>) -> Result<HashMap<T, u32>, CatalogError> {
    items
        .enumerate()
        .map(|(id, item)| Ok((item, to_u32(id)?)))
        .collect()
}

fn ends(lengths: impl Iterator<Item = usize>) -> Result<Vec<u32>, CatalogError> {
    lengths
        .scan(0, |end, length| {
            *end += length;
            Some(to_u32(*end))
        })
        .collect()
}

fn to_u32(value: usize) -> Result<u32, CatalogError> {
    u32::try_from(value).map_err(|_| too_large())
}

fn too_large() -> CatalogError {
    CatalogError::new(CatalogErrorKind::TooLarge)
}

fn invalid(name: &str) -> CatalogError {
    CatalogError::new(CatalogErrorKind::InvalidDefinition(name.to_string()))
}

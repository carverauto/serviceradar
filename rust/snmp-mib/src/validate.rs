//! The checks that a file has to pass before it is used. After them no lookup can go out
//! of bounds or run forever.

use crate::catalog::list;
use crate::entry::{rows, value};
use crate::format::{self, Counts, Layout};
use crate::key;
use crate::{CatalogError, CatalogErrorKind, Kind, Severity};

/// `words` and `bytes` are the same file.
pub(crate) fn validate(words: &[u32], bytes: &[u8]) -> Result<Layout, CatalogError> {
    if words[0] != format::MAGIC {
        return Err(CatalogError::new(CatalogErrorKind::NotACatalog));
    }
    if words[1] != format::VERSION {
        return Err(CatalogError::new(CatalogErrorKind::UnsupportedVersion(
            words[1],
        )));
    }
    let mut counts = [0; format::COUNT_WORDS];
    let (count_words, reserved) =
        words[format::COUNTS_AT..format::HEADER_WORDS].split_at(format::COUNT_WORDS);
    counts.copy_from_slice(count_words);
    let counts = Counts::from_words(counts);
    let layout = Layout::new(&counts)
        .filter(|layout| layout.file_len == bytes.len())
        .ok_or_else(|| CatalogError::damaged("the length does not match the header"))?;
    ensure(
        reserved.iter().all(|word| *word == 0)
            && bytes[layout.strings.end..].iter().all(|byte| *byte == 0),
        "unused space is not zero",
    )?;

    let file = File {
        words,
        keys: &bytes[layout.keys.clone()],
        strings: &bytes[layout.strings.clone()],
        layout: &layout,
        counts,
    };
    file.check_strings()?;
    file.check_lists()?;
    file.check_nodes()?;
    file.check_slots()?;
    Ok(layout)
}

fn ensure(condition: bool, check: &'static str) -> Result<(), CatalogError> {
    condition
        .then_some(())
        .ok_or_else(|| CatalogError::damaged(check))
}

struct File<'a> {
    words: &'a [u32],
    keys: &'a [u8],
    strings: &'a [u8],
    layout: &'a Layout,
    counts: Counts,
}

impl File<'_> {
    fn check_strings(&self) -> Result<(), CatalogError> {
        let ends = &self.words[self.layout.string_ends.clone()];
        ensure(
            ends.first() == Some(&0)
                && ends.is_sorted_by(|a, b| a < b)
                && are_ends(ends, self.counts.string_bytes),
            "string positions are wrong",
        )?;
        ensure(
            (0..ends.len()).all(|id| std::str::from_utf8(&self.strings[list(ends, id)]).is_ok()),
            "a string is not UTF-8",
        )
    }

    fn check_lists(&self) -> Result<(), CatalogError> {
        let modules = &self.words[self.layout.modules.clone()];
        ensure(
            modules.iter().all(|id| self.is_string(*id)),
            "a module name is missing",
        )?;

        let ends = &self.words[self.layout.enumeration_ends.clone()];
        let values = rows(&self.words[self.layout.values.clone()]);
        ensure(
            are_ends(ends, self.counts.values)
                && values.iter().all(|row| self.is_string(row[2]))
                && (0..ends.len())
                    .all(|id| values[list(ends, id)].is_sorted_by(|a, b| value(a) < value(b))),
            "an enumeration is wrong",
        )?;

        let ends = &self.words[self.layout.object_list_ends.clone()];
        let objects = rows(&self.words[self.layout.objects.clone()]);
        ensure(
            are_ends(ends, self.counts.objects)
                && objects.iter().all(|[start, len, name]| {
                    self.key(*start, *len).is_some() && self.is_string(*name)
                }),
            "a notification object is wrong",
        )
    }

    fn check_nodes(&self) -> Result<(), CatalogError> {
        let mut previous: &[u8] = &[];
        let (nodes, _) =
            self.words[self.layout.nodes.clone()].as_chunks::<{ format::NODE_WORDS }>();
        for node in nodes {
            let info = node[format::NODE_INFO];
            let key = self
                .key(node[format::NODE_KEY], info & format::KEY_LEN_MASK)
                .ok_or_else(|| CatalogError::damaged("an OID is wrong"))?;
            ensure(previous < key, "the OIDs are not in order")?;
            previous = key;

            let severity = (info >> format::SEVERITY_SHIFT) as u8;
            ensure(
                Kind::from_code((info >> format::KIND_SHIFT) as u8).is_some()
                    && (severity == 0 || Severity::from_code(severity).is_some())
                    && node[format::NODE_NAME] != 0
                    && self.is_string(node[format::NODE_NAME])
                    && self.is_string(node[format::NODE_HINT])
                    && self.is_string(node[format::NODE_UNITS])
                    && node[format::NODE_MODULE] < self.counts.modules
                    && node[format::NODE_ENUMERATION] <= self.counts.enumerations
                    && node[format::NODE_OBJECTS] <= self.counts.object_lists,
                "a node is wrong",
            )?;
        }
        Ok(())
    }

    /// Every node is in one slot, and the search for it does not cross an empty slot.
    fn check_slots(&self) -> Result<(), CatalogError> {
        let slots = &self.words[self.layout.slots.clone()];
        let nodes = &self.words[self.layout.nodes.clone()];
        let mut seen = vec![false; self.counts.nodes as usize];
        let empty = slots.iter().position(|slot| *slot == 0);
        let (true, Some(empty)) = (slots.len().is_power_of_two(), empty) else {
            return Err(CatalogError::damaged("the hash table is wrong"));
        };
        let mask = slots.len() - 1;
        let mut occupied_before = 0;
        for slot in (empty..empty + slots.len()).map(|slot| slot & mask) {
            let Some(node) = (slots[slot] as usize).checked_sub(1) else {
                occupied_before = 0;
                continue;
            };
            let first_visit = seen
                .get_mut(node)
                .is_some_and(|seen| !std::mem::replace(seen, true));
            ensure(first_visit, "the hash table is wrong")?;
            let words = &nodes[node * format::NODE_WORDS..];
            let len = words[format::NODE_INFO] & format::KEY_LEN_MASK;
            let home = self
                .key(words[format::NODE_KEY], len)
                .map(|key| key::hash(key) as usize & mask);
            ensure(
                home.is_some_and(|home| slot.wrapping_sub(home) & mask <= occupied_before),
                "the hash table is wrong",
            )?;
            occupied_before += 1;
        }
        ensure(
            seen.into_iter().all(|seen| seen),
            "an OID is missing from the hash table",
        )
    }

    fn is_string(&self, id: u32) -> bool {
        id < self.counts.strings
    }

    fn key(&self, start: u32, len: u32) -> Option<&[u8]> {
        let rest = self.keys.get(start as usize..)?;
        rest.get(..len as usize).filter(|key| key::is_valid(key))
    }
}

/// Whether `ends` are the ends of consecutive lists that fill `total` places.
fn are_ends(ends: &[u32], total: u32) -> bool {
    ends.is_sorted() && ends.last().copied().unwrap_or(0) == total
}

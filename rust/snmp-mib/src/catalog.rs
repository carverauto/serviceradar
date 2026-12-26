use crate::entry::Entry;
use crate::format::{self, Layout};
use crate::key::Key;
use crate::validate::validate;
use crate::{CatalogError, CatalogErrorKind};
use std::fs::File;
use std::io::Read;
use std::ops::Range;
use std::path::Path;

/// An open catalog: one aligned buffer that was checked in full.
#[derive(Debug)]
pub struct Catalog {
    buffer: Box<[u64]>,
    layout: Layout,
}

impl Catalog {
    /// Reads a catalog file into memory and checks it.
    pub fn open(path: &Path) -> Result<Self, CatalogError> {
        let io_error = |error: std::io::Error| {
            CatalogError::new(CatalogErrorKind::Io(format!("{}: {error}", path.display())))
        };
        let mut file = File::open(path).map_err(io_error)?;
        let len = file.metadata().map_err(io_error)?.len();
        let mut buffer = buffer(len)?;
        file.read_exact(bytemuck::cast_slice_mut(&mut buffer))
            .map_err(io_error)?;
        Self::from_buffer(buffer)
    }

    /// Copies a catalog into an aligned buffer and checks it.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CatalogError> {
        let mut buffer = buffer(bytes.len() as u64)?;
        bytemuck::cast_slice_mut(&mut buffer).copy_from_slice(bytes);
        Self::from_buffer(buffer)
    }

    fn from_buffer(buffer: Box<[u64]>) -> Result<Self, CatalogError> {
        let layout = validate(bytemuck::cast_slice(&buffer), bytemuck::cast_slice(&buffer))?;
        Ok(Self { buffer, layout })
    }

    /// The file content, for example to check its digest.
    pub fn as_bytes(&self) -> &[u8] {
        bytemuck::cast_slice(&self.buffer)
    }

    /// Number of OIDs in the catalog.
    pub fn len(&self) -> usize {
        self.layout.nodes.len() / format::NODE_WORDS
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// All OIDs, in the order of their encoded form.
    pub fn iter(&self) -> impl ExactSizeIterator<Item = Entry<'_>> {
        (0..self.len()).map(|node| Entry::new(self, node))
    }

    /// The entry with exactly this OID.
    pub fn get(&self, oid: &[u32]) -> Option<Entry<'_>> {
        let (entry, rest) = self.longest_from(oid, oid.len())?;
        rest.is_empty().then_some(entry)
    }

    /// The entry with the longest OID that `oid` starts with, and the numbers that follow
    /// it. For a column or a scalar these are the instance.
    pub fn longest_prefix<'o>(&self, oid: &'o [u32]) -> Option<(Entry<'_>, &'o [u32])> {
        self.longest_from(oid, 1)
    }

    /// Tries prefixes from the whole OID down to `shortest` numbers.
    fn longest_from<'o>(&self, oid: &'o [u32], shortest: usize) -> Option<(Entry<'_>, &'o [u32])> {
        let key = Key::new(oid);
        (shortest.max(1)..=key.len()).rev().find_map(|numbers| {
            let (bytes, hash) = key.prefix(numbers);
            Some((self.find(bytes, hash)?, &oid[numbers..]))
        })
    }

    fn find(&self, key: &[u8], hash: u32) -> Option<Entry<'_>> {
        let slots = self.words(&self.layout.slots);
        let mask = slots.len() - 1;
        let mut slot = hash as usize & mask;
        // The checks made sure that there is an empty slot, so this ends.
        while slots[slot] != 0 {
            let entry = Entry::new(self, slots[slot] as usize - 1);
            if entry.key() == key {
                return Some(entry);
            }
            slot = (slot + 1) & mask;
        }
        None
    }

    pub(crate) fn layout(&self) -> &Layout {
        &self.layout
    }

    pub(crate) fn words(&self, section: &Range<usize>) -> &[u32] {
        &bytemuck::cast_slice(&self.buffer)[section.clone()]
    }

    pub(crate) fn key_bytes(&self, start: u32, len: u32) -> &[u8] {
        let keys = &self.as_bytes()[self.layout.keys.clone()];
        &keys[start as usize..][..len as usize]
    }

    pub(crate) fn string(&self, id: u32) -> &str {
        let range = list(self.words(&self.layout.string_ends), id as usize);
        let strings = &self.as_bytes()[self.layout.strings.clone()];
        // Every string was checked when the catalog was opened.
        std::str::from_utf8(&strings[range]).unwrap_or_default()
    }
}

/// The range of list `id`, given the end of every list.
pub(crate) fn list(ends: &[u32], id: usize) -> Range<usize> {
    let start = if id == 0 { 0 } else { ends[id - 1] };
    start as usize..ends[id] as usize
}

fn buffer(len: u64) -> Result<Box<[u64]>, CatalogError> {
    if !len.is_multiple_of(8) || len < (format::HEADER_WORDS * 4) as u64 {
        return Err(CatalogError::damaged("the file is cut short"));
    }
    let words =
        usize::try_from(len / 8).map_err(|_| CatalogError::new(CatalogErrorKind::TooLarge))?;
    Ok(vec![0; words].into_boxed_slice())
}

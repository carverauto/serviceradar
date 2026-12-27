//! Layout of a catalog file.
//!
//! The file is a header of sixteen little-endian 32-bit words, eight sections of words
//! and two sections of bytes, padded with zeros to a multiple of eight bytes. The counts
//! in the header fix the position of every section.
//!
//! | Section | Content |
//! | --- | --- |
//! | slots | Hash table with open addressing: node number plus one, or 0 |
//! | nodes | [`NODE_WORDS`] words for each OID, ordered by key |
//! | modules | Module name, pack name |
//! | enumeration ends | End of each value list in the next section |
//! | enumeration values | Low and high half of the value, label |
//! | object list ends | End of each list in the next section |
//! | objects | Key position, key length, name |
//! | string ends | Byte offsets into the strings section, starting at 0 and strictly increasing |
//! | keys | Encoded OIDs, see `key.rs` |
//! | strings | UTF-8 text. String 0 is empty and stands for "none" |

use std::ops::Range;

pub(crate) const MAGIC: u32 = u32::from_le_bytes(*b"SRMC");
pub(crate) const VERSION: u32 = 1;

pub(crate) const HEADER_WORDS: usize = 16;
pub(crate) const HEADER_BYTES: usize = HEADER_WORDS * 4;
/// Magic and version come first, then the counts.
pub(crate) const COUNTS_AT: usize = 2;
pub(crate) const COUNT_WORDS: usize = 10;

pub(crate) const NODE_WORDS: usize = 8;
pub(crate) const MODULE_WORDS: usize = 2;
pub(crate) const VALUE_WORDS: usize = 3;
pub(crate) const OBJECT_WORDS: usize = 3;

/// Words of a node.
pub(crate) const NODE_KEY: usize = 0;
/// Bits 0 to 14 key length, 15 enumeration names bits, 16 to 23 kind, 24 to 31 severity.
pub(crate) const NODE_INFO: usize = 1;
pub(crate) const NODE_NAME: usize = 2;
pub(crate) const NODE_MODULE: usize = 3;
pub(crate) const NODE_HINT: usize = 4;
pub(crate) const NODE_UNITS: usize = 5;
/// Enumeration number plus one, or 0.
pub(crate) const NODE_ENUMERATION: usize = 6;
/// Object list number plus one, or 0.
pub(crate) const NODE_OBJECTS: usize = 7;

pub(crate) const KEY_LEN_MASK: u32 = 0x7fff;
pub(crate) const BITS_FLAG: u32 = 0x8000;
pub(crate) const KIND_SHIFT: u32 = 16;
pub(crate) const SEVERITY_SHIFT: u32 = 24;

/// Number of entries in each section, in header order.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct Counts {
    pub slots: u32,
    pub nodes: u32,
    pub modules: u32,
    pub enumerations: u32,
    pub values: u32,
    pub object_lists: u32,
    pub objects: u32,
    pub strings: u32,
    pub key_bytes: u32,
    pub string_bytes: u32,
}

impl Counts {
    pub(crate) fn to_words(self) -> [u32; COUNT_WORDS] {
        [
            self.slots,
            self.nodes,
            self.modules,
            self.enumerations,
            self.values,
            self.object_lists,
            self.objects,
            self.strings,
            self.key_bytes,
            self.string_bytes,
        ]
    }

    pub(crate) fn from_words(words: [u32; COUNT_WORDS]) -> Self {
        let [
            slots,
            nodes,
            modules,
            enumerations,
            values,
            object_lists,
            objects,
            strings,
            key_bytes,
            string_bytes,
        ] = words;
        Self {
            slots,
            nodes,
            modules,
            enumerations,
            values,
            object_lists,
            objects,
            strings,
            key_bytes,
            string_bytes,
        }
    }
}

/// Position of every section: words for the first eight, bytes for `keys` and `strings`.
#[derive(Debug, Clone)]
pub(crate) struct Layout {
    pub slots: Range<usize>,
    pub nodes: Range<usize>,
    pub modules: Range<usize>,
    pub enumeration_ends: Range<usize>,
    pub values: Range<usize>,
    pub object_list_ends: Range<usize>,
    pub objects: Range<usize>,
    pub string_ends: Range<usize>,
    pub keys: Range<usize>,
    pub strings: Range<usize>,
    /// Length of the file in bytes, padding included.
    pub file_len: usize,
}

impl Layout {
    /// Returns `None` if a position does not fit `usize`.
    pub(crate) fn new(counts: &Counts) -> Option<Self> {
        let mut end = HEADER_WORDS;
        let mut section = |count: u32, size: usize| {
            let start = end;
            end = start.checked_add(usize::try_from(count).ok()?.checked_mul(size)?)?;
            Some(start..end)
        };
        let slots = section(counts.slots, 1)?;
        let nodes = section(counts.nodes, NODE_WORDS)?;
        let modules = section(counts.modules, MODULE_WORDS)?;
        let enumeration_ends = section(counts.enumerations, 1)?;
        let values = section(counts.values, VALUE_WORDS)?;
        let object_list_ends = section(counts.object_lists, 1)?;
        let objects = section(counts.objects, OBJECT_WORDS)?;
        let string_ends = section(counts.strings, 1)?;
        let keys_start = end.checked_mul(4)?;
        let keys = keys_start..keys_start.checked_add(usize::try_from(counts.key_bytes).ok()?)?;
        let strings_end = keys
            .end
            .checked_add(usize::try_from(counts.string_bytes).ok()?)?;
        Some(Self {
            slots,
            nodes,
            modules,
            enumeration_ends,
            values,
            object_list_ends,
            objects,
            string_ends,
            strings: keys.end..strings_end,
            keys,
            file_len: strings_end.checked_next_multiple_of(8)?,
        })
    }
}

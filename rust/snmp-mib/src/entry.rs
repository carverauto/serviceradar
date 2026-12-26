use crate::catalog::{Catalog, list};
use crate::format;
use crate::key::Numbers;
use crate::{Kind, Severity};

/// One OID of a [`Catalog`].
#[derive(Debug, Clone, Copy)]
pub struct Entry<'a> {
    catalog: &'a Catalog,
    words: &'a [u32],
}

impl<'a> Entry<'a> {
    pub(crate) fn new(catalog: &'a Catalog, node: usize) -> Self {
        let nodes = catalog.words(&catalog.layout().nodes);
        let words = &nodes[node * format::NODE_WORDS..][..format::NODE_WORDS];
        Self { catalog, words }
    }

    pub(crate) fn key(&self) -> &'a [u8] {
        let len = self.words[format::NODE_INFO] & format::KEY_LEN_MASK;
        self.catalog.key_bytes(self.words[format::NODE_KEY], len)
    }

    pub fn oid(&self) -> impl Iterator<Item = u32> + 'a {
        Numbers(self.key())
    }

    pub fn name(&self) -> &'a str {
        self.catalog.string(self.words[format::NODE_NAME])
    }

    /// The module that gives this OID its name. Empty for a registered enterprise.
    pub fn module(&self) -> &'a str {
        self.catalog.string(self.module_words()[0])
    }

    /// The pack that the module comes from. Empty for a registered enterprise.
    pub fn pack(&self) -> &'a str {
        self.catalog.string(self.module_words()[1])
    }

    fn module_words(&self) -> &'a [u32] {
        let modules = self.catalog.words(&self.catalog.layout().modules);
        let module = self.words[format::NODE_MODULE] as usize;
        &modules[module * format::MODULE_WORDS..][..format::MODULE_WORDS]
    }

    pub fn kind(&self) -> Kind {
        let code = self.words[format::NODE_INFO] >> format::KIND_SHIFT;
        // Every kind was checked when the catalog was opened.
        Kind::from_code(code as u8).unwrap_or(Kind::Node)
    }

    pub fn severity(&self) -> Option<Severity> {
        let code = self.words[format::NODE_INFO] >> format::SEVERITY_SHIFT;
        Severity::from_code(code as u8)
    }

    pub fn display_hint(&self) -> Option<&'a str> {
        self.text(format::NODE_HINT)
    }

    pub fn units(&self) -> Option<&'a str> {
        self.text(format::NODE_UNITS)
    }

    fn text(&self, word: usize) -> Option<&'a str> {
        match self.words[word] {
            0 => None,
            id => Some(self.catalog.string(id)),
        }
    }

    pub fn enumeration(&self) -> Option<Enumeration<'a>> {
        let id = self.words[format::NODE_ENUMERATION].checked_sub(1)?;
        let layout = self.catalog.layout();
        let range = list(self.catalog.words(&layout.enumeration_ends), id as usize);
        Some(Enumeration {
            catalog: self.catalog,
            values: &rows(self.catalog.words(&layout.values))[range],
            bits: self.words[format::NODE_INFO] & format::BITS_FLAG != 0,
        })
    }

    /// The objects that a notification carries, in order.
    pub fn objects(&self) -> impl ExactSizeIterator<Item = ObjectRef<'a>> {
        let layout = self.catalog.layout();
        let range = match self.words[format::NODE_OBJECTS].checked_sub(1) {
            Some(id) => list(self.catalog.words(&layout.object_list_ends), id as usize),
            None => 0..0,
        };
        let catalog = self.catalog;
        rows(catalog.words(&layout.objects))[range]
            .iter()
            .map(move |[start, len, name]| ObjectRef {
                name: catalog.string(*name),
                key: catalog.key_bytes(*start, *len),
            })
    }
}

/// Both lists of rows in the format have three words in a row.
pub(crate) fn rows(words: &[u32]) -> &[[u32; 3]] {
    words.as_chunks().0
}

pub(crate) fn value(row: &[u32; 3]) -> i64 {
    (i64::from(row[1] as i32) << 32) | i64::from(row[0])
}

/// The labels of an integer or `BITS` object.
#[derive(Debug, Clone, Copy)]
pub struct Enumeration<'a> {
    catalog: &'a Catalog,
    values: &'a [[u32; 3]],
    bits: bool,
}

impl<'a> Enumeration<'a> {
    /// Whether the labels belong to bit positions of a `BITS` object, not to values.
    pub fn is_bits(&self) -> bool {
        self.bits
    }

    pub fn label(&self, wanted: i64) -> Option<&'a str> {
        let at = self.values.binary_search_by_key(&wanted, value).ok()?;
        Some(self.catalog.string(self.values[at][2]))
    }

    /// Values and labels, in increasing order.
    pub fn iter(&self) -> impl ExactSizeIterator<Item = (i64, &'a str)> {
        let catalog = self.catalog;
        self.values
            .iter()
            .map(move |row| (value(row), catalog.string(row[2])))
    }
}

/// An object that a notification carries. It has its own OID because the object can be
/// in another catalog.
#[derive(Debug, Clone, Copy)]
pub struct ObjectRef<'a> {
    name: &'a str,
    key: &'a [u8],
}

impl<'a> ObjectRef<'a> {
    pub fn name(&self) -> &'a str {
        self.name
    }

    pub fn oid(&self) -> impl Iterator<Item = u32> + 'a {
        Numbers(self.key)
    }
}

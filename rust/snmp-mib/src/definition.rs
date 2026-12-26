use crate::{Kind, Severity};
use std::sync::Arc;

/// Everything the catalog keeps about one OID. This is the input of
/// [`write_catalog`](crate::write_catalog).
#[derive(Debug, Clone)]
pub struct Definition {
    pub(crate) oid: Vec<u32>,
    pub(crate) name: Arc<str>,
    pub(crate) module: Arc<str>,
    pub(crate) pack: Arc<str>,
    pub(crate) kind: Kind,
    pub(crate) severity: Option<Severity>,
    pub(crate) display_hint: Arc<str>,
    pub(crate) units: Arc<str>,
    pub(crate) bits: bool,
    pub(crate) values: Vec<(i64, Arc<str>)>,
    pub(crate) objects: Vec<(Arc<str>, Vec<u32>)>,
}

impl Definition {
    pub fn new(
        oid: Vec<u32>,
        name: impl Into<Arc<str>>,
        module: impl Into<Arc<str>>,
        pack: impl Into<Arc<str>>,
        kind: Kind,
    ) -> Self {
        Self {
            oid,
            name: name.into(),
            module: module.into(),
            pack: pack.into(),
            kind,
            severity: None,
            display_hint: Arc::default(),
            units: Arc::default(),
            bits: false,
            values: Vec::new(),
            objects: Vec::new(),
        }
    }

    /// Takes name, module and pack from another definition of the same OID.
    pub fn with_name_of(mut self, other: &Self) -> Self {
        self.name = other.name.clone();
        self.module = other.module.clone();
        self.pack = other.pack.clone();
        self
    }

    pub fn with_severity(mut self, severity: Option<Severity>) -> Self {
        self.severity = severity;
        self
    }

    /// An empty text means that the object has no display hint.
    pub fn with_display_hint(mut self, display_hint: impl Into<Arc<str>>) -> Self {
        self.display_hint = display_hint.into();
        self
    }

    /// An empty text means that the object has no units.
    pub fn with_units(mut self, units: impl Into<Arc<str>>) -> Self {
        self.units = units.into();
        self
    }

    /// Labels for integer values. The first label of a repeated value is kept.
    pub fn with_enumeration(mut self, values: Vec<(i64, Arc<str>)>) -> Self {
        self.bits = false;
        self.values = values;
        self
    }

    /// Labels for the bit positions of a `BITS` object.
    pub fn with_bits(mut self, positions: Vec<(i64, Arc<str>)>) -> Self {
        self.bits = true;
        self.values = positions;
        self
    }

    /// Name and OID of the objects that a notification carries, in order.
    pub fn with_objects(mut self, objects: Vec<(Arc<str>, Vec<u32>)>) -> Self {
        self.objects = objects;
        self
    }
}

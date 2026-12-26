//! The detail file: one JSON object per line, in a fixed order, for import into CNPG.
//!
//! First come the modules, then the OIDs of the catalog. Every OID names its parent,
//! which is the closest OID above it that is in the catalog.

use crate::CompileError;
use crate::library::{Library, ModuleId};
use crate::names::Entry;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::sync::Arc;

/// What the detail file says about one definition.
#[derive(Debug, Default, Serialize)]
pub(crate) struct Detail {
    kind: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    status: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    access: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    syntax: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    index: Vec<String>,
    #[serde(skip_serializing_if = "String::is_empty")]
    description: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    reference: String,
}

impl Detail {
    pub fn new(
        kind: impl ToString,
        status: impl ToString,
        description: &str,
        reference: &str,
    ) -> Self {
        Self {
            kind: kind.to_string(),
            status: status.to_string(),
            description: description.to_string(),
            reference: reference.to_string(),
            ..Self::default()
        }
    }

    pub fn with_object(
        mut self,
        access: impl ToString,
        syntax: String,
        index: impl Iterator<Item = String>,
    ) -> Self {
        self.access = access.to_string();
        self.syntax = syntax;
        self.index = index.collect();
        self
    }

    pub fn is_object_or_notification(&self) -> bool {
        !self.access.is_empty() || self.is_notification()
    }

    /// Also an SMIv1 trap.
    pub fn is_notification(&self) -> bool {
        self.kind == "notification"
    }
}

/// What the detail file says about one module.
#[derive(Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
pub(crate) struct ModuleDetail {
    pack: Arc<str>,
    module: Arc<str>,
    file: Arc<str>,
    file_sha256: String,
    revision: Arc<str>,
    organization: String,
    contact: String,
    description: String,
    imports: BTreeSet<String>,
}

impl ModuleDetail {
    pub fn new(library: &Library, id: ModuleId, module: mib_rs::Module<'_>) -> Self {
        let source = &library.modules[id];
        let file = &library.files[source.file];
        let imports = source.parsed.imports.iter();
        Self {
            pack: library.pack_name(source.pack).clone(),
            module: source.parsed.name.clone(),
            file: file.path.clone(),
            file_sha256: hex(&Sha256::digest(&file.bytes)),
            revision: source.parsed.revision.clone(),
            organization: module.organization().to_string(),
            contact: module.contact_info().to_string(),
            description: module.description().to_string(),
            imports: imports.map(|import| import.module.clone()).collect(),
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Line<'a> {
    Module(&'a ModuleDetail),
    Oid {
        oid: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        parent: Option<String>,
        name: &'a str,
        module: &'a str,
        pack: &'a str,
        #[serde(flatten)]
        detail: &'a Detail,
    },
}

/// `entries` are in the order of their OIDs.
pub(crate) fn write(modules: &[ModuleDetail], entries: &[Entry]) -> Result<Vec<u8>, CompileError> {
    let mut file = Vec::new();
    let mut add = |line: &Line| {
        serde_json::to_writer(&mut file, line)
            .map_err(|error| CompileError::internal(error.to_string()))?;
        file.push(b'\n');
        Ok(())
    };
    for module in modules {
        add(&Line::Module(module))?;
    }
    // In this order every OID comes after the OIDs above it.
    let mut above: Vec<&[u32]> = Vec::new();
    for entry in entries {
        while above
            .last()
            .is_some_and(|parent| !entry.oid.starts_with(parent))
        {
            above.pop();
        }
        add(&Line::Oid {
            oid: dotted(&entry.oid),
            parent: above.last().map(|parent| dotted(parent)),
            name: &entry.name,
            module: &entry.module,
            pack: &entry.pack,
            detail: &entry.detail,
        })?;
        above.push(&entry.oid);
    }
    Ok(file)
}

pub(crate) fn dotted(oid: &[u32]) -> String {
    let numbers: Vec<String> = oid.iter().map(u32::to_string).collect();
    numbers.join(".")
}

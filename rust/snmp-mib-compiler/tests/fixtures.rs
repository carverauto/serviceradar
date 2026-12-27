//! Invented modules, and a collection of packs on disk.

use serde_json::{Value, json};
use snmp_mib::Catalog;
use snmp_mib_compiler::{CompileError, Manifest, Output, compile};
use std::path::{Path, PathBuf};
use tempfile::TempDir;

/// A module with a table, two notifications and a textual convention, below the invented
/// enterprise number 99999.
pub const TANK_MIB: &str = r#"
ACME-TANK-MIB DEFINITIONS ::= BEGIN
IMPORTS
    MODULE-IDENTITY, OBJECT-TYPE, NOTIFICATION-TYPE, Integer32, enterprises
        FROM SNMPv2-SMI
    TEXTUAL-CONVENTION FROM SNMPv2-TC;

acmeTankMib MODULE-IDENTITY
    LAST-UPDATED "202601020000Z"
    ORGANIZATION "Acme Tanks"
    CONTACT-INFO "support@example.com"
    DESCRIPTION "Tanks."
    ::= { enterprises acme(99999) 2 }

TankState ::= TEXTUAL-CONVENTION
    STATUS current
    DESCRIPTION "State of a tank."
    SYNTAX INTEGER { ok(1), leaking(2) }

TankLitres ::= TEXTUAL-CONVENTION
    DISPLAY-HINT "d-1"
    STATUS current
    DESCRIPTION "Tenths of a litre."
    SYNTAX Integer32

tankTable OBJECT-TYPE
    SYNTAX SEQUENCE OF TankEntry
    MAX-ACCESS not-accessible
    STATUS current
    DESCRIPTION "All tanks."
    ::= { acmeTankMib 1 }

tankEntry OBJECT-TYPE
    SYNTAX TankEntry
    MAX-ACCESS not-accessible
    STATUS current
    DESCRIPTION "One tank."
    INDEX { tankIndex }
    ::= { tankTable 1 }

TankEntry ::= SEQUENCE {
    tankIndex Integer32,
    tankLevel TankLitres,
    tankState TankState,
    tankFlags BITS
}

tankIndex OBJECT-TYPE
    SYNTAX Integer32 (1..10)
    MAX-ACCESS not-accessible
    STATUS current
    DESCRIPTION "Number of the tank."
    ::= { tankEntry 1 }

tankLevel OBJECT-TYPE
    SYNTAX TankLitres
    UNITS "litres"
    MAX-ACCESS read-only
    STATUS current
    DESCRIPTION "Level."
    ::= { tankEntry 2 }

tankState OBJECT-TYPE
    SYNTAX TankState
    MAX-ACCESS read-only
    STATUS current
    DESCRIPTION "State."
    ::= { tankEntry 3 }

tankFlags OBJECT-TYPE
    SYNTAX BITS { heated(0), covered(1) }
    MAX-ACCESS read-only
    STATUS current
    DESCRIPTION "Flags."
    ::= { tankEntry 4 }

tankLow NOTIFICATION-TYPE
    OBJECTS { tankLevel, tankState }
    STATUS current
    DESCRIPTION "A tank is almost empty."
    ::= { acmeTankMib 0 1 }
END
"#;

/// A module with one scalar, `name` at `{ enterprises number 1 }`.
pub fn scalar_module(module: &str, name: &str, number: u32) -> String {
    module_text(module, &scalar(name, &format!("enterprises {number} 1")))
}

pub fn module_text(module: &str, body: &str) -> String {
    format!(
        "{module} DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI;\n\
         {body}\nEND\n"
    )
}

pub fn scalar(name: &str, oid: &str) -> String {
    format!(
        "{name} OBJECT-TYPE\n SYNTAX Integer32\n MAX-ACCESS read-only\n STATUS current\n \
         DESCRIPTION \"x\"\n ::= {{ {oid} }}\n"
    )
}

/// Packs of MIB files in a temporary directory.
pub struct Collection {
    dir: TempDir,
    packs: Vec<Value>,
    lists: Vec<(&'static str, Value)>,
}

impl Collection {
    pub fn new() -> Self {
        Self {
            dir: tempfile::tempdir().unwrap(),
            packs: Vec::new(),
            lists: Vec::new(),
        }
    }

    /// One vendor pack with one file, `acme/module.mib`.
    pub fn single(text: &str) -> Self {
        Self::new().pack("acme", "vendor", &[("module.mib", text)])
    }

    /// Adds a pack after the ones that are already there. Its files are listed in the
    /// order given here.
    pub fn pack(mut self, name: &str, class: &str, files: &[(&str, &str)]) -> Self {
        let directory = self.dir.path().join(name);
        std::fs::create_dir_all(&directory).unwrap();
        let listed: Vec<Value> = files
            .iter()
            .map(|(file, text)| {
                std::fs::write(directory.join(file), text).unwrap();
                json!({"path": format!("{name}/{file}")})
            })
            .collect();
        self.packs
            .push(json!({"name": name, "class": class, "files": listed}));
        self
    }

    /// Changes a field of the last pack.
    pub fn with(mut self, field: &str, value: Value) -> Self {
        self.packs.last_mut().unwrap()[field] = value;
        self
    }

    /// Adds the list `severities` or `enterprise_numbers`.
    pub fn list(mut self, field: &'static str, value: Value) -> Self {
        self.lists.push((field, value));
        self
    }

    pub fn path(&self) -> &Path {
        self.dir.path()
    }

    pub fn manifest(&self) -> PathBuf {
        let mut manifest = json!({"packs": self.packs});
        for (field, value) in &self.lists {
            let file = format!("{field}.json");
            std::fs::write(self.path().join(&file), value.to_string()).unwrap();
            manifest[field] = json!(file);
        }
        let path = self.path().join("manifest.json");
        std::fs::write(&path, manifest.to_string()).unwrap();
        path
    }

    pub fn try_compile(&self) -> Result<Compiled, CompileError> {
        Ok(Compiled::new(compile(&Manifest::read(&self.manifest())?)?))
    }

    pub fn compile(&self) -> Compiled {
        self.try_compile().unwrap()
    }
}

pub struct Compiled {
    pub output: Output,
    pub catalog: Catalog,
    pub report: Value,
}

impl Compiled {
    fn new(output: Output) -> Self {
        Self {
            catalog: Catalog::from_bytes(output.catalog()).unwrap(),
            report: serde_json::from_slice(output.report()).unwrap(),
            output,
        }
    }

    /// `MODULE::name` of an OID, or an empty text.
    pub fn name(&self, oid: &[u32]) -> String {
        self.catalog.get(oid).map_or_else(String::new, |entry| {
            format!("{}::{}", entry.module(), entry.name())
        })
    }

    /// The findings of one kind as (file, line, name, reason).
    pub fn findings(&self, kind: &str) -> Vec<(&str, u64, &str, &str)> {
        let findings = self.report["findings"].as_array().unwrap();
        findings
            .iter()
            .filter(|finding| finding["kind"] == kind)
            .map(|finding| {
                (
                    finding["file"].as_str().unwrap(),
                    finding["line"].as_u64().unwrap(),
                    finding["name"].as_str().unwrap_or(""),
                    finding["reason"].as_str().unwrap(),
                )
            })
            .collect()
    }

    pub fn detail(&self) -> Vec<Value> {
        let text = std::str::from_utf8(self.output.detail()).unwrap();
        text.lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }
}

/// 1.3.6.1.4.1 followed by `rest`.
pub fn enterprise(rest: &[u32]) -> Vec<u32> {
    [&[1, 3, 6, 1, 4, 1], rest].concat()
}

/// The line of the first line of `text` that contains `part`.
pub fn line_of(text: &str, part: &str) -> u64 {
    let at = text.lines().position(|line| line.contains(part)).unwrap();
    at as u64 + 1
}

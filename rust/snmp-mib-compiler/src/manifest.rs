use crate::CompileError;
use crate::limits::MAX_LIST_BYTES;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use snmp_mib::Severity;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::Read;
use std::path::{Component, Path, PathBuf};

/// The input of a compile: packs of MIB files in order of precedence.
///
/// ```json
/// {
///   "packs": [
///     {"name": "standard", "class": "standard", "files": [{"path": "std/IF-MIB.mib"}]},
///     {"name": "acme", "class": "vendor", "enterprises": [99999],
///      "files": [{"path": "acme/tank.mib", "module": "ACME-TANK-MIB"}]}
///   ],
///   "severities": "severities.json",
///   "enterprise_numbers": "enterprises.json"
/// }
/// ```
///
/// Paths are relative to the manifest. `severities` is a list of
/// `{"module", "notification", "severity"}`, and `enterprise_numbers` is an object from
/// number to organisation name.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Manifest {
    pub(crate) packs: Vec<Pack>,
    #[serde(default)]
    severities: Option<PathBuf>,
    #[serde(default)]
    enterprise_numbers: Option<PathBuf>,
    #[serde(skip)]
    base: PathBuf,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Pack {
    pub name: String,
    pub class: PackClass,
    /// Enterprise numbers whose names this pack decides.
    #[serde(default)]
    pub enterprises: Vec<u32>,
    /// The modules can be imported but are not in the output. Every file then needs its
    /// module name, and only files that are imported are read. The output is then meant to
    /// be read together with a catalog of these packs, and leaves out names that only
    /// label a step inside the OID of a definition and names of enterprise numbers.
    #[serde(default)]
    pub import_only: bool,
    pub files: Vec<PackFile>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum PackClass {
    Operator,
    Standard,
    Vendor,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct PackFile {
    pub path: PathBuf,
    #[serde(default)]
    pub module: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct SeverityEntry {
    module: String,
    notification: String,
    severity: String,
}

/// Severity of a notification, by module and name.
pub(crate) type Severities = BTreeMap<(String, String), Severity>;

impl Manifest {
    pub fn read(path: &Path) -> Result<Self, CompileError> {
        let mut manifest: Self = read_json(path)?;
        manifest.base = path.parent().unwrap_or(Path::new("")).to_path_buf();
        for file in manifest.packs.iter_mut().flat_map(|pack| &mut pack.files) {
            file.path = plain(&file.path)?;
        }
        manifest.check()?;
        Ok(manifest)
    }

    fn check(&self) -> Result<(), CompileError> {
        let mut names: Vec<&str> = self.packs.iter().map(|pack| &*pack.name).collect();
        names.sort_unstable();
        if let Some(pair) = names.windows(2).find(|pair| pair[0] == pair[1]) {
            let message = format!("pack {:?} is listed twice", pair[0]);
            return Err(CompileError::manifest(message));
        }
        for pack in self.packs.iter().filter(|pack| pack.import_only) {
            if let Some(file) = pack.files.iter().find(|file| file.module.is_none()) {
                return Err(CompileError::manifest(format!(
                    "{} is in the import-only pack {:?} and needs a module name",
                    file.path.display(),
                    pack.name
                )));
            }
        }
        Ok(())
    }

    /// The location of a listed file, which has to be below the manifest.
    pub(crate) fn locate(&self, path: &Path) -> Result<PathBuf, CompileError> {
        Ok(self.base.join(plain(path)?))
    }

    pub(crate) fn severities(&self) -> Result<Severities, CompileError> {
        let Some(path) = &self.severities else {
            return Ok(Severities::new());
        };
        let entries: Vec<SeverityEntry> = read_json(&self.locate(path)?)?;
        let mut severities = Severities::new();
        for entry in entries {
            let place = format!("{}::{}", entry.module, entry.notification);
            let severity = Severity::from_name(&entry.severity).ok_or_else(|| {
                let message = format!("{place} has the unknown severity {:?}", entry.severity);
                CompileError::manifest(message)
            })?;
            let key = (entry.module, entry.notification);
            if severities.insert(key, severity).is_some() {
                let message = format!("{place} has two severities");
                return Err(CompileError::manifest(message));
            }
        }
        Ok(severities)
    }

    pub(crate) fn enterprise_numbers(&self) -> Result<BTreeMap<u32, String>, CompileError> {
        match &self.enterprise_numbers {
            Some(path) => read_json(&self.locate(path)?),
            None => Ok(BTreeMap::new()),
        }
    }
}

/// The parts of a path below the manifest, joined by "/". A part "." says nothing.
fn plain(path: &Path) -> Result<PathBuf, CompileError> {
    let parts = path.components().filter(|part| *part != Component::CurDir);
    let plain: PathBuf = parts.clone().collect();
    let inside = parts
        .clone()
        .all(|part| matches!(part, Component::Normal(_)));
    if !inside || plain.as_os_str().is_empty() {
        let message = format!("{path:?} is not a file below the manifest");
        return Err(CompileError::manifest(message));
    }
    Ok(plain)
}

fn read_json<T: DeserializeOwned>(path: &Path) -> Result<T, CompileError> {
    let bytes = read_file(path, MAX_LIST_BYTES)?;
    serde_json::from_slice(&bytes)
        .map_err(|error| CompileError::manifest(format!("{}: {error}", path.display())))
}

/// Reads a regular file of at most `max` bytes.
pub(crate) fn read_file(path: &Path, max: u64) -> Result<Vec<u8>, CompileError> {
    let error = |error| CompileError::io(path, &error);
    // Opening a pipe would wait for a writer.
    if !path.metadata().map_err(error)?.is_file() {
        let not_a_file = std::io::Error::other("it is not a regular file");
        return Err(CompileError::io(path, &not_a_file));
    }
    let mut bytes = Vec::new();
    let file = File::open(path).map_err(error)?;
    file.take(max + 1).read_to_end(&mut bytes).map_err(error)?;
    if bytes.len() as u64 > max {
        let place = path.display().to_string();
        return Err(CompileError::limit(
            "file size in bytes",
            max as usize,
            place,
        ));
    }
    Ok(bytes)
}

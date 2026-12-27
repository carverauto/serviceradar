//! Every module of the manifest, and which copy of a module each pack uses.

use crate::limits::{MAX_FILE_BYTES, MAX_MODULES};
use crate::manifest::{Manifest, Pack, PackClass, PackFile, read_file};
use crate::parsed::{ParsedModule, parse};
use crate::report::{Finding, FindingKind};
use crate::{CompileError, parsed::ParsedFile};
use sha2::{Digest, Sha256};
use std::cmp::Reverse;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Range;
use std::path::Path;
use std::sync::Arc;

/// Position in [`Library::modules`].
pub(crate) type ModuleId = usize;

#[derive(Debug, Clone)]
pub(crate) struct SourceFile {
    pub path: Arc<str>,
    pub bytes: Arc<[u8]>,
    pub sha256: [u8; 32],
}

#[derive(Debug)]
pub(crate) struct LibraryModule {
    /// Position in the manifest.
    pub pack: usize,
    pub file: usize,
    pub parsed: ParsedModule,
}

#[derive(Debug)]
pub(crate) struct Library<'m> {
    manifest: &'m Manifest,
    names: Vec<Arc<str>>,
    pub files: Vec<SourceFile>,
    pub modules: Vec<LibraryModule>,
    /// For each pack, the copy of a module that it uses.
    index: Vec<BTreeMap<Arc<str>, ModuleId>>,
    /// For each pack, every copy of a module that was read.
    copies: Vec<BTreeMap<Arc<str>, Vec<ModuleId>>>,
    /// For each import-only pack, the files that were not read yet.
    unread: Vec<BTreeMap<&'m str, Vec<&'m PackFile>>>,
    /// Pack, path and module of every file of an import-only pack.
    listed: HashSet<(usize, &'m Path, &'m str)>,
    /// The files that were read, by pack and listed path. A file with several modules can
    /// be listed once for each.
    read: HashMap<(usize, &'m Path), Range<ModuleId>>,
    findings: Vec<Finding>,
}

impl<'m> Library<'m> {
    /// Reads every file, except those of import-only packs.
    pub fn read(manifest: &'m Manifest) -> Result<Self, CompileError> {
        let packs = &manifest.packs;
        let mut library = Self {
            manifest,
            names: packs.iter().map(|pack| pack.name.as_str().into()).collect(),
            files: Vec::new(),
            modules: Vec::new(),
            index: vec![BTreeMap::new(); packs.len()],
            copies: vec![BTreeMap::new(); packs.len()],
            unread: vec![BTreeMap::new(); packs.len()],
            listed: HashSet::new(),
            read: HashMap::new(),
            findings: Vec::new(),
        };
        for (number, pack) in packs.iter().enumerate() {
            // The order in the manifest must not matter.
            let mut files: Vec<&PackFile> = pack.files.iter().collect();
            files.sort_by_key(|file| &file.path);
            for file in files {
                match &file.module {
                    Some(module) if pack.import_only => {
                        library.listed.insert((number, &file.path, module));
                        library.unread[number].entry(module).or_default().push(file);
                    }
                    _ => library.add(number, file)?,
                }
            }
        }
        Ok(library)
    }

    pub fn pack(&self, number: usize) -> &'m Pack {
        &self.manifest.packs[number]
    }

    pub fn has_import_only_pack(&self) -> bool {
        self.manifest.packs.iter().any(|pack| pack.import_only)
    }

    pub fn pack_name(&self, number: usize) -> &Arc<str> {
        &self.names[number]
    }

    /// The modules that a pack contributes, by name.
    pub fn modules_of(&self, pack: usize) -> impl Iterator<Item = ModuleId> {
        self.index[pack].values().copied()
    }

    /// The copy of a module in one pack.
    pub fn in_pack(&mut self, pack: usize, module: &str) -> Result<Option<ModuleId>, CompileError> {
        for file in self.unread[pack].remove(module).unwrap_or_default() {
            self.add(pack, file)?;
        }
        Ok(self.index[pack].get(module).copied())
    }

    /// Packs in the order in which an import is looked up after the own pack.
    pub fn other_packs(&self, own: usize) -> impl Iterator<Item = (usize, PackClass)> + use<> {
        let packs = self.manifest.packs.iter().enumerate();
        let mut packs: Vec<_> = packs
            .map(|(number, pack)| (number, pack.class))
            .filter(|(number, _)| *number != own)
            .collect();
        packs.sort_by_key(|(_, class)| *class != PackClass::Standard);
        packs.into_iter()
    }

    pub fn finding(&self, kind: FindingKind, module: ModuleId, line: usize) -> Finding {
        let module = &self.modules[module];
        Finding {
            kind,
            pack: self.names[module.pack].clone(),
            file: self.files[module.file].path.clone(),
            line,
            module: module.parsed.name.clone(),
            name: Arc::default(),
            reason: String::new(),
        }
    }

    fn add(&mut self, pack: usize, listed: &'m PackFile) -> Result<(), CompileError> {
        let key = (pack, listed.path.as_path());
        let modules = match self.read.get(&key) {
            Some(modules) => modules.clone(),
            None => {
                let modules = self.add_file(pack, listed)?;
                self.read.insert(key, modules.clone());
                modules
            }
        };
        if let Some(wanted) = &listed.module
            && !self.modules[modules]
                .iter()
                .any(|module| **wanted == *module.parsed.name)
        {
            self.findings.push(Finding {
                kind: FindingKind::ModuleMismatch,
                pack: self.names[pack].clone(),
                file: listed.path.to_string_lossy().into(),
                line: 1,
                module: Arc::default(),
                name: Arc::default(),
                reason: format!("the manifest lists module {wanted:?} for this file"),
            });
        }
        Ok(())
    }

    fn add_file(
        &mut self,
        pack: usize,
        listed: &PackFile,
    ) -> Result<Range<ModuleId>, CompileError> {
        let path: Arc<str> = listed.path.to_string_lossy().into();
        let location = self.manifest.locate(&listed.path)?;
        let bytes: Arc<[u8]> = read_file(&location, MAX_FILE_BYTES)?.into();
        let ParsedFile { modules, outside } = parse(&path, bytes.clone())?;
        let file = self.files.len();
        let sha256 = Sha256::digest(&bytes).into();
        self.files.push(SourceFile {
            path,
            bytes,
            sha256,
        });
        if self.modules.len() + modules.len() > MAX_MODULES {
            let place = self.files[file].path.to_string();
            return Err(CompileError::limit("module count", MAX_MODULES, place));
        }

        let nothing = modules.is_empty();
        for (number, (line, reason)) in outside.into_iter().enumerate() {
            let kind = match number {
                0 if nothing => FindingKind::NothingLoaded,
                _ => FindingKind::ParseError,
            };
            self.report_file(kind, pack, file, line, reason);
        }
        let first = self.modules.len();
        for parsed in modules {
            let added = self.modules.len();
            let name = parsed.name.clone();
            if let Some((line, date)) = &parsed.invalid_revision {
                let reason =
                    format!("LAST-UPDATED {date:?} is not a date, so the module has no revision");
                self.report_file(FindingKind::InvalidRevision, pack, file, *line, reason);
            }
            let line = parsed.line;
            self.modules.push(LibraryModule { pack, file, parsed });
            // An import reads only the files that are listed for it, so a module that is not
            // listed would be there or not depending on what else is imported.
            let key = (pack, listed.path.as_path(), &*name);
            if self.pack(pack).import_only && !self.listed.contains(&key) {
                let reason = format!(
                    "the manifest does not list module {:?} for this file",
                    &*name
                );
                self.report_file(FindingKind::ModuleMismatch, pack, file, line, reason);
                continue;
            }
            self.copies[pack].entry(name).or_default().push(added);
            self.choose_copy(pack, added);
        }
        Ok(first..self.modules.len())
    }

    /// Keeps the newest copy of a module in a pack, or the first by path.
    fn choose_copy(&mut self, pack: usize, added: ModuleId) {
        let name = self.modules[added].parsed.name.clone();
        let rank = |id: ModuleId| {
            let module = &self.modules[id];
            let path = &self.files[module.file].path;
            (Reverse(&module.parsed.revision), path, id)
        };
        let used = match self.index[pack].get(&name) {
            Some(&current) if rank(current) < rank(added) => current,
            _ => added,
        };
        self.index[pack].insert(name, used);
    }

    /// What reading the files found, with every unused copy of a module.
    pub fn take_findings(&mut self) -> Vec<Finding> {
        for pack in 0..self.copies.len() {
            for (name, copies) in std::mem::take(&mut self.copies[pack]) {
                let used = self.index[pack][&name];
                for unused in copies.into_iter().filter(|&copy| copy != used) {
                    self.report_copy(unused, used);
                }
            }
        }
        std::mem::take(&mut self.findings)
    }

    fn report_copy(&mut self, unused: ModuleId, used: ModuleId) {
        let line = self.modules[unused].parsed.line;
        let mut finding = self.finding(FindingKind::DuplicateModule, unused, line);
        let copy = &self.modules[used];
        let (path, line) = (&self.files[copy.file].path, copy.parsed.line);
        finding.reason = format!("the copy in {path}, line {line} is used");
        self.findings.push(finding);
    }

    fn report_file(
        &mut self,
        kind: FindingKind,
        pack: usize,
        file: usize,
        line: usize,
        reason: String,
    ) {
        self.findings.push(Finding {
            kind,
            pack: self.names[pack].clone(),
            file: self.files[file].path.clone(),
            line,
            module: Arc::default(),
            name: Arc::default(),
            reason,
        });
    }
}

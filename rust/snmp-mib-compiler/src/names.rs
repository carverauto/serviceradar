//! Chooses one name for every OID.

use crate::candidates::{Candidate, ENTERPRISES, Rank};
use crate::detail::{Detail, dotted};
use crate::library::{Library, ModuleId};
use crate::manifest::Severities;
use crate::report::{Finding, FindingKind};
use snmp_mib::{Definition, Kind, Severity};
use std::collections::btree_map;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// The names of every OID so far.
pub(crate) struct Names {
    severities: Severities,
    used_severities: BTreeSet<(String, String)>,
    oids: BTreeMap<Vec<u32>, Slot>,
}

struct Slot {
    winner: Candidate,
    /// The best object or notification that lost.
    described: Option<Candidate>,
    /// The best definition of every other name. A label like `OTHER-MIB.pumps(9)` is a name
    /// of its own for each module in front of it.
    losers: BTreeMap<(Arc<str>, Option<Arc<str>>), Loser>,
}

struct Loser {
    rank: Rank,
    module: ModuleId,
    of_module: Arc<str>,
    line: usize,
}

/// One OID of the finished catalog, for the detail file.
pub(crate) struct Entry {
    pub oid: Vec<u32>,
    pub name: Arc<str>,
    pub module: Arc<str>,
    pub pack: Arc<str>,
    pub detail: Detail,
}

impl Names {
    pub fn new(severities: Severities) -> Self {
        Self {
            severities,
            used_severities: BTreeSet::new(),
            oids: BTreeMap::new(),
        }
    }

    pub fn add(&mut self, library: &Library, mut candidate: Candidate) {
        candidate.severity = self.severity(library, &candidate);
        match self.oids.entry(candidate.oid.clone()) {
            btree_map::Entry::Vacant(slot) => {
                slot.insert(Slot {
                    winner: candidate,
                    described: None,
                    losers: BTreeMap::new(),
                });
            }
            btree_map::Entry::Occupied(mut slot) => slot.get_mut().add(candidate),
        }
    }

    fn severity(&mut self, library: &Library, candidate: &Candidate) -> Option<Severity> {
        if !candidate.detail.is_notification() || self.severities.is_empty() {
            return None;
        }
        let module = library.modules[candidate.module].parsed.name.to_string();
        let key = (module, candidate.rank.name().to_string());
        let severity = *self.severities.get(&key)?;
        self.used_severities.insert(key);
        Some(severity)
    }

    /// Returns the catalog in the order of the OIDs, and reports the names that lost.
    pub fn finish(
        self,
        library: &Library,
        enterprises: BTreeMap<u32, String>,
        findings: &mut Vec<Finding>,
    ) -> (Vec<Definition>, Vec<Entry>) {
        for (module, name) in self.severities.keys() {
            if !self
                .used_severities
                .contains(&(module.clone(), name.clone()))
            {
                findings.push(Finding {
                    kind: FindingKind::UnusedSeverity,
                    pack: Arc::default(),
                    file: Arc::default(),
                    line: 0,
                    module: module.as_str().into(),
                    name: name.as_str().into(),
                    reason: "the output has no notification with this name".to_string(),
                });
            }
        }

        let mut catalog = BTreeMap::new();
        for (oid, slot) in self.oids {
            slot.report(library, &oid, findings);
            let module = &library.modules[slot.winner.module];
            // A plain name keeps what another module of the pack says about the OID. Packs
            // of different vendors can use one OID for different things.
            let described = slot.described.filter(|described| {
                slot.winner.rank.is_plain() && library.modules[described.module].pack == module.pack
            });
            // The severity comes from the definition that gives the kind.
            let (definition, detail, severity) = match described {
                Some(described) => (
                    described.definition.with_name_of(&slot.winner.definition),
                    described.detail,
                    described.severity,
                ),
                None => (
                    slot.winner.definition,
                    slot.winner.detail,
                    slot.winner.severity,
                ),
            };
            let entry = Entry {
                oid: oid.clone(),
                name: slot.winner.rank.name().clone(),
                module: slot.winner.of_module,
                pack: library.pack_name(module.pack).clone(),
                detail,
            };
            catalog.insert(oid, (definition.with_severity(severity), entry));
        }
        // Readers ask the catalog of the import-only packs after this one, so a registered
        // name here would hide a definition there.
        let enterprises = (!library.has_import_only_pack()).then_some(enterprises);
        let enterprises = enterprises.into_iter().flatten();
        for (number, name) in enterprises.filter(|(_, name)| !name.is_empty()) {
            let oid = [ENTERPRISES.as_slice(), &[number]].concat();
            let name: Arc<str> = name.into();
            catalog.entry(oid.clone()).or_insert_with(|| {
                let entry = Entry {
                    oid: oid.clone(),
                    name: name.clone(),
                    module: Arc::default(),
                    pack: Arc::default(),
                    detail: Detail::new("enterprise", "", "", ""),
                };
                (Definition::new(oid, name, "", "", Kind::Enterprise), entry)
            });
        }
        catalog.into_values().unzip()
    }
}

impl Slot {
    fn add(&mut self, mut candidate: Candidate) {
        if candidate.rank < self.winner.rank {
            std::mem::swap(&mut candidate, &mut self.winner);
        }
        let qualifier = candidate
            .rank
            .is_foreign()
            .then(|| candidate.of_module.clone());
        let name = (candidate.rank.name().clone(), qualifier);
        let loser = Loser {
            rank: candidate.rank.clone(),
            module: candidate.module,
            of_module: candidate.of_module.clone(),
            line: candidate.line,
        };
        match self.losers.entry(name) {
            btree_map::Entry::Vacant(slot) => {
                slot.insert(loser);
            }
            btree_map::Entry::Occupied(mut slot) if loser.rank < slot.get().rank => {
                slot.insert(loser);
            }
            btree_map::Entry::Occupied(_) => {}
        }
        let best = self.described.as_ref().map(|described| &described.rank);
        if !candidate.rank.is_plain() && best.is_none_or(|best| candidate.rank < *best) {
            self.described = Some(candidate);
        }
    }

    fn report(&self, library: &Library, oid: &[u32], findings: &mut Vec<Finding>) {
        let winner = &library.modules[self.winner.module];
        for ((name, _), loser) in &self.losers {
            let foreign = loser.rank.is_foreign() || self.winner.rank.is_foreign();
            if name == self.winner.rank.name()
                && (!foreign || loser.of_module == self.winner.of_module)
            {
                continue;
            }
            let mut finding = library.finding(FindingKind::NameConflict, loser.module, loser.line);
            finding.module = loser.of_module.clone();
            finding.name = name.clone();
            finding.reason = format!(
                "{} is named {}::{} by pack {}, file {}, line {}",
                dotted(oid),
                self.winner.of_module,
                self.winner.rank.name(),
                library.pack_name(winner.pack),
                library.files[winner.file].path,
                self.winner.line
            );
            findings.push(finding);
        }
    }
}

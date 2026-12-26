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
    /// The best definition of every other name.
    losers: BTreeMap<Arc<str>, Loser>,
    /// From the best definition that has a severity, which can be a loser.
    severity: Option<(Rank, Severity)>,
}

struct Loser {
    rank: Rank,
    module: ModuleId,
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

    pub fn add(&mut self, library: &Library, candidate: Candidate) {
        let severity = self.severity(library, &candidate);
        match self.oids.entry(candidate.oid.clone()) {
            btree_map::Entry::Vacant(slot) => {
                slot.insert(Slot {
                    winner: candidate,
                    described: None,
                    losers: BTreeMap::new(),
                    severity,
                });
            }
            btree_map::Entry::Occupied(mut slot) => slot.get_mut().add(candidate, severity),
        }
    }

    fn severity(&mut self, library: &Library, candidate: &Candidate) -> Option<(Rank, Severity)> {
        if !candidate.detail.is_object_or_notification() || self.severities.is_empty() {
            return None;
        }
        let module = library.modules[candidate.module].parsed.name.to_string();
        let key = (module, candidate.rank.name().to_string());
        let severity = *self.severities.get(&key)?;
        self.used_severities.insert(key);
        Some((candidate.rank.clone(), severity))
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
                    reason: "no module defines this notification".to_string(),
                });
            }
        }

        let mut catalog = BTreeMap::new();
        for (oid, slot) in self.oids {
            slot.report(library, &oid, findings);
            let module = &library.modules[slot.winner.module];
            let severity = slot.severity.map(|(_, severity)| severity);
            // A plain name keeps what another module of the pack says about the OID. Packs
            // of different vendors can use one OID for different things.
            let described = slot.described.filter(|described| {
                slot.winner.rank.is_plain() && library.modules[described.module].pack == module.pack
            });
            let (definition, detail) = match described {
                Some(described) => (
                    described.definition.with_name_of(&slot.winner.definition),
                    described.detail,
                ),
                None => (slot.winner.definition, slot.winner.detail),
            };
            let entry = Entry {
                oid: oid.clone(),
                name: slot.winner.rank.name().clone(),
                module: module.parsed.name.clone(),
                pack: library.pack_name(module.pack).clone(),
                detail,
            };
            catalog.insert(oid, (definition.with_severity(severity), entry));
        }
        for (number, name) in enterprises.into_iter().filter(|(_, name)| !name.is_empty()) {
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
    fn add(&mut self, mut candidate: Candidate, severity: Option<(Rank, Severity)>) {
        self.severity = [self.severity.take(), severity].into_iter().flatten().min();
        if candidate.rank < self.winner.rank {
            std::mem::swap(&mut candidate, &mut self.winner);
        }
        let name = candidate.rank.name().clone();
        let loser = Loser {
            rank: candidate.rank.clone(),
            module: candidate.module,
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
        for (name, loser) in &self.losers {
            if name == self.winner.rank.name() {
                continue;
            }
            let mut finding = library.finding(FindingKind::NameConflict, loser.module, loser.line);
            finding.name = name.clone();
            finding.reason = format!(
                "{} is named {}::{} by pack {}, file {}, line {}",
                dotted(oid),
                winner.parsed.name,
                self.winner.rank.name(),
                library.pack_name(winner.pack),
                library.files[winner.file].path,
                self.winner.line
            );
            findings.push(finding);
        }
    }
}

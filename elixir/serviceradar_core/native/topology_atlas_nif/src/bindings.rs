//! Join fresh inventory to the exact device and endpoint before publication.
//! No traffic, interface labels from the browser or shared uplink guesses.
use std::collections::{HashMap, HashSet};

use rustler::{NifTaggedEnum, NifUnitEnum};

use crate::model::{device_pair, RelationRow, Result, PAGE_LIMIT};

#[derive(NifTaggedEnum)]
pub enum Binding {
    Physical(String, i32, String, Option<String>),
    Guest(String, i32, String, String),
    Tunnel(String, i32, String),
    Ambiguous(String, Option<i32>, String, Option<String>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, NifUnitEnum)]
pub enum Side {
    Source,
    Target,
    Both,
}

#[derive(Default)]
pub struct Bindings(HashMap<String, Ports>);

#[derive(Default)]
struct Ports {
    by_mac: HashMap<u64, Option<i32>>,
    physical: HashMap<i32, Option<(String, Option<u64>)>>,
    tunnels: HashMap<String, Option<i32>>,
    by_name: HashMap<String, Option<i32>>,
    by_guest: HashMap<String, Option<(i32, String)>>,
}

// Conflicts remain ambiguous across page boundaries, independent of order.
fn record<K: std::hash::Hash + Eq, V: Eq>(map: &mut HashMap<K, Option<V>>, key: K, value: V) {
    map.entry(key)
        .and_modify(|prior| {
            if prior.as_ref() != Some(&value) {
                *prior = None;
            }
        })
        .or_insert(Some(value));
}

pub(crate) fn is_mac(value: &str) -> bool {
    mac(value).is_some()
}

/// Decodes a legacy 6-byte colon-hex string (`xx:xx:xx:xx:xx:xx`) into 6
/// printable ASCII characters (`0x20..=0x7e`).
pub(crate) fn decode_colon_hex_ascii(value: &str) -> Option<String> {
    let bytes = value.as_bytes();
    if bytes.len() != 17 {
        return None;
    }
    let mut decoded = [0_u8; 6];
    for (i, slot) in decoded.iter_mut().enumerate() {
        if i > 0 && bytes[i * 3 - 1] != b':' {
            return None;
        }
        let hi = char::from(bytes[i * 3]).to_digit(16)?;
        let lo = char::from(bytes[i * 3 + 1]).to_digit(16)?;
        let byte = u8::try_from((hi << 4) | lo).ok()?;
        if !(0x20..=0x7e).contains(&byte) {
            return None;
        }
        *slot = byte;
    }
    String::from_utf8(decoded.to_vec()).ok()
}

fn mac(value: &str) -> Option<u64> {
    let (width, separator) = match value.len() {
        12 => (12, None),
        14 => (4, Some(b'.')),
        17 => (
            2,
            Some(
                *value
                    .as_bytes()
                    .get(2)
                    .filter(|&&c| matches!(c, b':' | b'-'))?,
            ),
        ),
        _ => return None,
    };
    let mut result = 0_u64;
    for (i, byte) in value.bytes().enumerate() {
        if i % (width + 1) == width {
            if Some(byte) != separator {
                return None;
            }
        } else {
            result = (result << 4) | u64::from(char::from(byte).to_digit(16)?);
        }
    }
    (result != 0 && result & (1 << 40) == 0).then_some(result)
}

type BoundPorts = [(i32, String); 2];

enum ForwardingMatch {
    Both(BoundPorts),
    PeerOnly {
        peer_is_source: bool,
        index: i32,
        name: String,
    },
}
type Pair<'a> = (&'a str, &'a str);
type SwitchPort<'a> = (&'a str, i32);

type CableEnd<'a> = (&'a str, Option<i32>, Option<&'a str>, &'a str);

fn cable_ends(row: &RelationRow) -> [CableEnd<'_>; 2] {
    let (a, b) = (row.source_id.as_str(), row.target_id.as_str());
    [
        (a, row.source_if_index, row.source_if_name.as_deref(), b),
        (b, row.target_if_index, row.target_if_name.as_deref(), a),
    ]
}

#[derive(Default)]
struct Forwarding<'a> {
    cables: HashMap<Pair<'a>, Option<usize>>,
    /// Device and peer of each cable end stored without an index. Only these
    /// ends let a learned report claim a port.
    unplaced: HashSet<Pair<'a>>,
    reports: HashMap<Pair<'a>, Option<(i32, Option<u64>)>>,
    learned: HashMap<Pair<'a>, Option<i32>>,
    occupants: HashMap<SwitchPort<'a>, Option<&'a str>>,
    neighbors: HashMap<SwitchPort<'a>, Option<&'a str>>,
}

impl<'a> Forwarding<'a> {
    fn collect(rows: &'a [RelationRow], learned: &HashSet<String>, inventory: &Bindings) -> Self {
        let mut table = Self::default();
        for (i, row) in rows.iter().enumerate() {
            if row.stale || !row.active || !row.is_cable() {
                continue;
            }
            let (a, b) = (row.source_id.as_str(), row.target_id.as_str());
            record(&mut table.cables, device_pair(a, b), i);
            for (device, index, label, peer) in cable_ends(row) {
                let named = label.and_then(|label| inventory.named_port(device, label));
                let contradictory = inventory.contradicts(device, index, label);
                if index.is_none() {
                    table.unplaced.insert((device, peer));
                }
                for port in index.into_iter().chain(named) {
                    record(&mut table.neighbors, (device, port), peer);
                    if contradictory {
                        table.neighbors.insert((device, port), None);
                    }
                }
            }
        }
        for row in rows {
            if row.stale || !row.active || !learned.contains(&row.relation_id) {
                continue;
            }
            let Some(index) = row.source_if_index else {
                continue;
            };
            let (a, b) = (row.source_id.as_str(), row.target_id.as_str());
            let named = row
                .source_if_name
                .as_deref()
                .and_then(|label| inventory.named_port(a, label));
            let contradictory = cable_ends(row)
                .into_iter()
                .any(|(device, index, label, _)| inventory.contradicts(device, index, label));
            // Trunks can learn many downstream stations. Only a physical
            // neighbor whose cable has no known port here competes for this one.
            let unplaced = table.unplaced.contains(&(a, b));
            let cabled = table.cables.contains_key(&device_pair(a, b));
            for port in std::iter::once(index).chain(named) {
                record(&mut table.occupants, (a, port), b);
                if unplaced {
                    record(&mut table.neighbors, (a, port), b);
                }
            }
            if cabled && contradictory {
                table.learned.insert((a, b), None);
                table.reports.insert((a, b), None);
            } else if cabled {
                record(&mut table.learned, (a, b), index);
                record(
                    &mut table.reports,
                    (a, b),
                    (index, row.target_if_name.as_deref().and_then(mac)),
                );
            }
        }
        // A report the peer does not return places its switch on the peer's
        // port when nothing else identifies the cable there.
        let placed: Vec<_> = rows
            .iter()
            .filter(|row| !row.stale && row.active && learned.contains(&row.relation_id))
            .filter_map(|row| {
                let (a, b) = (row.source_id.as_str(), row.target_id.as_str());
                let cable = (*table.cables.get(&device_pair(a, b))?)?;
                let occupant = table.occupants.get(&(a, row.source_if_index?));
                if table.reports.contains_key(&(b, a)) || occupant != Some(&Some(b)) {
                    return None;
                }
                let port = inventory.named_port(b, row.target_if_name.as_deref()?)?;
                let identified =
                    cable_ends(&rows[cable])
                        .into_iter()
                        .any(|(id, index, label, _)| {
                            id == b
                                && (index.is_some()
                                    || label.is_some_and(|l| inventory.named_port(b, l).is_some()))
                        });
                (!identified).then_some((a, b, port))
            })
            .collect();
        for (a, b, port) in placed {
            record(&mut table.neighbors, (b, port), a);
            record(&mut table.learned, (b, a), port);
        }
        table
    }

    // A learned address never creates a cable. Each numeric port belongs
    // to its reporting device. A learned label never supplies a port, but one
    // that names a different port rules the report out.
    fn resolve(
        &self,
        inventory: &Bindings,
        switch: &str,
        peer: &str,
        chassis: &str,
        label: Option<&str>,
    ) -> Option<BoundPorts> {
        let (local, Some(peer_mac)) = (*self.reports.get(&(switch, peer))?)? else {
            return None;
        };
        let (switch_port, Some(address)) = inventory.port(switch, local)? else {
            return None;
        };
        if mac(chassis)? != *address
            || peer_mac == *address
            || self.neighbors.get(&(switch, local)) != Some(&Some(peer))
        {
            return None;
        }
        let remote = match self.reports.get(&(peer, switch)) {
            // Reciprocal reports can disambiguate ports sharing a chassis
            // address. Conflicting reports must not fall back to one side.
            Some(&Some((index, Some(seen))))
                if seen == *address
                    && self.neighbors.get(&(peer, index)) == Some(&Some(switch)) =>
            {
                index
            }
            None if self.occupants.get(&(switch, local)) == Some(&Some(peer)) => {
                let index = (*inventory.0.get(peer)?.by_mac.get(&peer_mac)?)?;
                if self
                    .neighbors
                    .get(&(peer, index))
                    .is_some_and(|other| *other != Some(switch))
                {
                    return None;
                }
                index
            }
            _ => return None,
        };
        let (nic, address) = inventory.port(peer, remote)?;
        if label.is_some_and(|label| label != nic && mac(label) != Some(peer_mac)) {
            return None;
        }
        (*address == Some(peer_mac)).then(|| [(local, switch_port.clone()), (remote, nic.clone())])
    }

    // When a direct physical cable omits the switch label, carries the peer's
    // MAC, and a single-sided switch forwarding report corroborates that exact
    // MAC, bind only the peer's unique active physical NIC. Leave the switch
    // port unbound so a multi-occupant trunk is never attributed to one peer.
    fn resolve_peer_nic(
        &self,
        inventory: &Bindings,
        switch: &str,
        peer: &str,
        switch_label: Option<&str>,
        peer_label: Option<&str>,
    ) -> Option<(i32, String)> {
        if switch_label.is_some() || self.reports.contains_key(&(peer, switch)) {
            return None;
        }
        let cable_mac = mac(peer_label?)?;
        let (local, Some(learned_mac)) = (*self.reports.get(&(switch, peer))?)? else {
            return None;
        };
        if learned_mac != cable_mac || self.neighbors.get(&(switch, local)) != Some(&Some(peer)) {
            return None;
        }
        let remote = (*inventory.0.get(peer)?.by_mac.get(&cable_mac)?)?;
        if self
            .neighbors
            .get(&(peer, remote))
            .is_some_and(|other| *other != Some(switch))
        {
            return None;
        }
        let (nic, address) = inventory.port(peer, remote)?;
        (*address == Some(cable_mac)).then(|| (remote, nic.clone()))
    }

    fn matches(
        &self,
        rows: &[RelationRow],
        inventory: &Bindings,
    ) -> HashMap<usize, Option<ForwardingMatch>> {
        let mut matches = HashMap::new();
        for (i, row) in rows.iter().enumerate() {
            if !row.is_cable()
                || row.stale
                || !row.active
                || row.source_if_index.is_some()
                || row.target_if_index.is_some()
            {
                continue;
            }
            let (a, b) = (row.source_id.as_str(), row.target_id.as_str());
            if !self.reports.contains_key(&(a, b)) && !self.reports.contains_key(&(b, a)) {
                continue;
            }
            // A report in either direction rules out falling back to the last
            // active port for a chassis MAC when it cannot be corroborated.
            let ports = match self.cables.get(&device_pair(a, b)) {
                Some(&Some(unique)) if unique == i => {
                    let (source, target) =
                        (row.source_if_name.as_deref(), row.target_if_name.as_deref());
                    source
                        .and_then(|chassis| self.resolve(inventory, a, b, chassis, target))
                        .map(ForwardingMatch::Both)
                        .or_else(|| {
                            let mut ports = self.resolve(inventory, b, a, target?, source)?;
                            ports.reverse();
                            Some(ForwardingMatch::Both(ports))
                        })
                        .or_else(|| {
                            let (index, name) =
                                self.resolve_peer_nic(inventory, a, b, source, target)?;
                            Some(ForwardingMatch::PeerOnly {
                                peer_is_source: false,
                                index,
                                name,
                            })
                        })
                        .or_else(|| {
                            let (index, name) =
                                self.resolve_peer_nic(inventory, b, a, target, source)?;
                            Some(ForwardingMatch::PeerOnly {
                                peer_is_source: true,
                                index,
                                name,
                            })
                        })
                }
                _ => None,
            };
            matches.insert(i, ports);
        }
        matches
    }

    // A port that two neighbors claim measures neither of their cables. A
    // cable missing an index also needs its learned ports to agree on one.
    fn contested(&self, rows: &[RelationRow], inventory: &Bindings) -> HashSet<usize> {
        rows.iter()
            .enumerate()
            .filter(|(_, row)| row.is_cable() && row.active && !row.stale)
            .filter(|(_, row)| {
                let partial = row.source_if_index.is_none() || row.target_if_index.is_none();
                cable_ends(row)
                    .into_iter()
                    .any(|(device, index, label, peer)| {
                        let named = label.and_then(|label| inventory.named_port(device, label));
                        let learned = match self.learned.get(&(device, peer)) {
                            Some(None) if partial => return true,
                            Some(&Some(port)) if partial => Some(port),
                            _ => None,
                        };
                        let disagrees =
                            matches!((index.or(named), learned), (Some(a), Some(b)) if a != b);
                        disagrees
                            || index
                                .into_iter()
                                .chain(named)
                                .chain(learned)
                                .any(|port| self.neighbors.get(&(device, port)) == Some(&None))
                    })
            })
            .map(|(i, _)| i)
            .collect()
    }
}

impl Bindings {
    pub fn add(&mut self, rows: Vec<Binding>) -> Result<()> {
        if rows.len() > PAGE_LIMIT {
            return Err("page exceeds 500 rows".into());
        }
        for row in &rows {
            let (id, index, name) = match row {
                Binding::Physical(id, index, name, _)
                | Binding::Tunnel(id, index, name)
                | Binding::Guest(id, index, name, _) => (id, index, name),
                Binding::Ambiguous(id, index, ..)
                    if id.is_empty() || index.is_some_and(|index| index <= 0) =>
                {
                    return Err("invalid interface binding".into());
                }
                Binding::Ambiguous(..) => continue,
            };
            if id.is_empty()
                || *index <= 0
                || name.is_empty()
                || matches!(row, Binding::Guest(_,_,_,guest) if guest.is_empty() || guest == id)
            {
                return Err("invalid interface binding".into());
            }
        }
        for row in rows {
            match row {
                Binding::Physical(id, index, name, address) => {
                    let ports = self.0.entry(id).or_default();
                    let address = address.as_deref().and_then(mac);
                    record(&mut ports.physical, index, (name.clone(), address));
                    record(&mut ports.by_name, name, index);
                    if let Some(key) = address {
                        record(&mut ports.by_mac, key, index);
                    }
                }
                Binding::Tunnel(id, index, name) => {
                    record(&mut self.0.entry(id).or_default().tunnels, name, index);
                }
                Binding::Guest(id, index, name, guest) => {
                    let ports = self.0.entry(id).or_default();
                    record(&mut ports.by_guest, guest, (index, name));
                }
                // A port without a usable identity still competes for its keys.
                Binding::Ambiguous(id, index, name, address) => {
                    let ports = self.0.entry(id).or_default();
                    if let Some(index) = index {
                        ports.physical.insert(index, None);
                    }
                    ports.tunnels.insert(name.clone(), None);
                    ports.by_name.insert(name, None);
                    if let Some(key) = address.as_deref().and_then(mac) {
                        ports.by_mac.insert(key, None);
                    }
                }
            }
        }
        Ok(())
    }

    pub(crate) fn named_port(&self, id: &str, label: &str) -> Option<i32> {
        let ports = self.0.get(id)?;
        match mac(label) {
            Some(key) => *ports.by_mac.get(&key)?,
            None => *ports.by_name.get(label)?,
        }
    }

    pub(crate) fn mac_port(&self, id: &str, label: &str) -> Option<Option<i32>> {
        let key = mac(label)?;
        self.0.get(id)?.by_mac.get(&key).copied()
    }

    pub(crate) fn name_port(&self, id: &str, label: &str) -> Option<Option<i32>> {
        self.0.get(id)?.by_name.get(label).copied()
    }

    fn contradicts(&self, id: &str, index: Option<i32>, label: Option<&str>) -> bool {
        let named = label.and_then(|label| self.named_port(id, label));
        matches!((index, named), (Some(index), Some(named)) if index != named)
    }

    // Only a hardware address supplies a port. A name can still contradict one.
    fn resolve_port(&self, id: &str, label: Option<&str>, index: &mut Option<i32>) -> bool {
        let Some(port) = label
            .filter(|label| mac(label).is_some())
            .and_then(|label| self.named_port(id, label))
        else {
            return false;
        };
        *index.get_or_insert(port) == port
    }

    fn tunnel(&self, device: &str, index: Option<i32>, name: Option<&str>) -> bool {
        index.is_some() && index == name.and_then(|name| self.tunnel_port(device, name))
    }

    pub(crate) fn tunnel_port(&self, id: &str, name: &str) -> Option<i32> {
        *self.0.get(id)?.tunnels.get(name)?
    }

    fn contradicts_tunnel(&self, id: &str, index: Option<i32>, name: Option<&str>) -> bool {
        let named = name.and_then(|name| self.tunnel_port(id, name));
        matches!((index, named), (Some(index), Some(named)) if index != named)
    }

    /// Returns the relations whose own evidence rules out a measurement, and the
    /// ports that cables claim without binding them. The caller keeps the first
    /// when it coalesces reports and lets no other link measure the second.
    pub fn apply_internal(
        &self,
        rows: &mut [RelationRow],
        learned: &HashSet<String>,
    ) -> (HashSet<String>, HashMap<String, HashSet<i32>>) {
        let table = Forwarding::collect(rows, learned, self);
        let mut matches = table.matches(rows, self);
        let contested = table.contested(rows, self);
        let claims: Vec<_> = table
            .neighbors
            .iter()
            .filter(|(&(device, _), peer)| {
                peer.is_none_or(|peer| table.unplaced.contains(&(device, peer)))
            })
            .map(|(&(device, port), peer)| (device.to_owned(), port, peer.map(str::to_owned)))
            .collect();
        let mut conflicts = HashSet::new();
        for (i, row) in rows.iter_mut().enumerate() {
            match matches.remove(&i) {
                Some(Some(ForwardingMatch::Both(
                    [(source, source_name), (target, target_name)],
                ))) => {
                    row.source_if_index = Some(source);
                    row.source_if_name = Some(source_name);
                    row.target_if_index = Some(target);
                    row.target_if_name = Some(target_name);
                    row.telemetry_eligible = true;
                }
                Some(Some(ForwardingMatch::PeerOnly {
                    peer_is_source,
                    index,
                    name,
                })) => {
                    if contested.contains(&i) {
                        row.telemetry_eligible = false;
                        conflicts.insert(row.relation_id.clone());
                    } else {
                        if peer_is_source {
                            row.source_if_index = Some(index);
                            row.source_if_name = Some(name);
                        } else {
                            row.target_if_index = Some(index);
                            row.target_if_name = Some(name);
                        }
                        row.telemetry_eligible = true;
                    }
                }
                Some(None) => row.telemetry_eligible = false,
                None => {
                    if self.apply(row) | contested.contains(&i) {
                        row.telemetry_eligible = false;
                        conflicts.insert(row.relation_id.clone());
                    }
                }
            }
        }
        let ends: HashSet<_> = rows
            .iter()
            .filter(|row| row.is_cable() && row.active && !row.stale)
            .flat_map(|row| cable_ends(row).map(|(device, index, _, peer)| (device, peer, index)))
            .collect();
        let mut unbound: HashMap<String, HashSet<i32>> = HashMap::new();
        for (device, port, peer) in claims {
            let bound = peer
                .as_deref()
                .is_some_and(|peer| ends.contains(&(device.as_str(), peer, Some(port))));
            if !bound {
                unbound.entry(device).or_default().insert(port);
            }
        }
        (conflicts, unbound)
    }

    /// An index absent from inventory is unknown, not contested.
    pub(crate) fn contests(&self, id: &str, index: i32) -> bool {
        self.0
            .get(id)
            .is_some_and(|ports| ports.physical.get(&index) == Some(&None))
    }

    pub(crate) fn port_name(&self, id: &str, index: i32) -> Option<&str> {
        self.port(id, index).map(|(name, _)| name.as_str())
    }

    fn port(&self, id: &str, index: i32) -> Option<&(String, Option<u64>)> {
        self.0.get(id)?.physical.get(&index)?.as_ref()
    }

    /// Returns whether the relation names a different port than its index.
    pub fn apply(&self, row: &mut RelationRow) -> bool {
        if row.stale || !row.active {
            return false;
        }
        match (row.kind.as_str(), row.evidence_class.as_deref()) {
            ("CANONICAL_TOPOLOGY", Some("direct-logical")) => {
                row.telemetry_eligible = row.role.as_deref() == Some("wireguard")
                    && self.tunnel(
                        &row.source_id,
                        row.source_if_index,
                        row.source_if_name.as_deref(),
                    )
                    && self.tunnel(
                        &row.target_id,
                        row.target_if_index,
                        row.target_if_name.as_deref(),
                    );
                cable_ends(row)
                    .into_iter()
                    .any(|(id, index, name, _)| self.contradicts_tunnel(id, index, name))
            }
            ("CANONICAL_TOPOLOGY", Some("direct-physical" | "direct")) if row.role.is_none() => {
                // Resolve both endpoint MACs before coalescing reciprocal reports.
                // The overlay still needs fresh rates on a globally exclusive port.
                let contradictory = cable_ends(row)
                    .into_iter()
                    .any(|(id, index, label, _)| self.contradicts(id, index, label));
                let source = self.resolve_port(
                    &row.source_id,
                    row.source_if_name.as_deref(),
                    &mut row.source_if_index,
                );
                let target = self.resolve_port(
                    &row.target_id,
                    row.target_if_name.as_deref(),
                    &mut row.target_if_index,
                );
                row.telemetry_eligible |= source || target;
                contradictory
            }
            ("ATTACHED_TO", Some("direct-physical")) if row.role.is_none() => {
                let contradictory = self.contradicts(
                    &row.target_id,
                    row.target_if_index,
                    row.target_if_name.as_deref(),
                );
                row.telemetry_eligible = self.resolve_port(
                    &row.target_id,
                    row.target_if_name.as_deref(),
                    &mut row.target_if_index,
                );
                contradictory
            }
            ("HOSTED_ON", Some("hosted-virtual")) if row.role.is_none() => {
                let Some(Some((index, name))) = self
                    .0
                    .get(&row.target_id)
                    .and_then(|ports| ports.by_guest.get(&row.source_id))
                else {
                    return false;
                };
                let agrees = row
                    .target_if_index
                    .is_none_or(|existing| existing == *index)
                    && row
                        .target_if_name
                        .as_ref()
                        .is_none_or(|existing| existing == name);
                if agrees {
                    row.target_if_index = Some(*index);
                    row.target_if_name = Some(name.clone());
                    row.telemetry_eligible = true;
                }
                !agrees
            }
            ("EGRESSES_TO", Some("external-egress")) => {
                let Some(name) = row.source_if_name.as_ref() else {
                    return false;
                };
                let Some(&Some(index)) = self
                    .0
                    .get(&row.source_id)
                    .and_then(|ports| ports.by_name.get(name))
                else {
                    return false;
                };
                let agrees = row.source_if_index.is_none_or(|existing| existing == index);
                if agrees {
                    row.source_if_index = Some(index);
                    row.telemetry_eligible = true;
                }
                !agrees
            }
            _ => false,
        }
    }
}

impl RelationRow {
    // Only a reconciliation can grant telemetry to these kinds. The original
    // graph flag is discarded on import. Cold reads retain the published grant.
    pub fn dedicated_endpoint(&self) -> Option<Side> {
        if self.stale || !self.active || !self.telemetry_eligible {
            return None;
        }
        match (self.kind.as_str(), self.evidence_class.as_deref()) {
            _ if self.is_wireguard_peer()
                && self.target_if_index.is_some()
                && self.source_if_index.is_some() =>
            {
                Some(Side::Both)
            }
            ("ATTACHED_TO", Some("direct-physical")) | ("HOSTED_ON", Some("hosted-virtual"))
                if self.role.is_none() && self.target_if_index.is_some() =>
            {
                Some(Side::Target)
            }
            ("EGRESSES_TO", Some("external-egress")) if self.source_if_index.is_some() => {
                Some(Side::Source)
            }
            _ => None,
        }
    }
}

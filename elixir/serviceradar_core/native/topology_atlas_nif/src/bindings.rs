//! Join fresh inventory to the exact device and endpoint before publication.
//! No traffic, interface labels from the browser or shared uplink guesses.
use std::collections::{HashMap, HashSet};

use rustler::{NifTaggedEnum, NifUnitEnum};

use crate::model::{RelationRow, Result, PAGE_LIMIT};

#[derive(NifTaggedEnum)]
pub enum Binding {
    Physical(String, i32, String, Option<String>),
    Guest(String, i32, String, String),
    Tunnel(String, i32, String),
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
            }
        }
        Ok(())
    }

    fn physical(&self, id: &str, name: Option<&str>) -> Option<i32> {
        let key = mac(name?)?;
        *self.0.get(id)?.by_mac.get(&key)?
    }

    fn resolve_port(&self, id: &str, name: Option<&str>, index: &mut Option<i32>) -> bool {
        let Some(port) = self.physical(id, name) else {
            return false;
        };
        *index.get_or_insert(port) == port
    }

    fn tunnel(&self, device: &str, index: Option<i32>, name: Option<&str>) -> bool {
        let Some((index, name)) = index.zip(name) else {
            return false;
        };
        self.0.get(device).and_then(|ports| ports.tunnels.get(name)) == Some(&Some(index))
    }

    // A learned address alone never creates a cable. Fill only an existing
    // direct relation whose switch MAC and peer NIC both match inventory.
    // A numeric port belongs to the reporting switch. Ignore learned labels.
    pub fn corroborate(&self, rows: &mut [RelationRow], learned: &HashSet<String>) {
        if learned.is_empty() {
            return;
        }
        let mut pairs = HashMap::new();
        let mut occupants = HashMap::new();
        for row in rows.iter() {
            if row.stale || !row.active || !learned.contains(&row.relation_id) {
                continue;
            }
            let Some(index) = row.source_if_index else {
                continue;
            };
            record(&mut occupants, (&row.source_id, index), &row.target_id);
            record(
                &mut pairs,
                (&row.source_id, &row.target_id),
                (
                    index,
                    self.physical(&row.target_id, row.target_if_name.as_deref()),
                ),
            );
        }
        let mut candidates = HashMap::new();
        for (i, row) in rows.iter().enumerate() {
            if row.stale || !row.active || !row.is_cable() {
                continue;
            }
            let mut endpoints = [&row.source_id, &row.target_id];
            endpoints.sort_unstable();
            record(&mut candidates, endpoints, i);
        }
        let mut matches = Vec::new();
        for i in candidates.into_values().flatten() {
            let row = &rows[i];
            if row.source_if_index.is_some() || row.target_if_index.is_some() {
                continue;
            }
            let (switch, peer, chassis, reverse) = match (&row.source_if_name, &row.target_if_name)
            {
                (Some(name), None) => (&row.source_id, &row.target_id, name, false),
                (None, Some(name)) => (&row.target_id, &row.source_id, name, true),
                _ => continue,
            };
            let Some(&Some((local, Some(remote)))) = pairs.get(&(switch, peer)) else {
                continue;
            };
            if occupants.get(&(switch, local)) != Some(&Some(peer)) {
                continue;
            }
            let Some((switch_port, Some(address))) = self.port(switch, local) else {
                continue;
            };
            if mac(chassis) != Some(*address) {
                continue;
            }
            let Some((nic, _)) = self.port(peer, remote) else {
                continue;
            };
            let mut ports = [(local, switch_port.clone()), (remote, nic.clone())];
            if reverse {
                ports.reverse();
            }
            matches.push((i, ports));
        }
        for (i, [(source, source_name), (target, target_name)]) in matches {
            let row = &mut rows[i];
            row.source_if_index = Some(source);
            row.source_if_name = Some(source_name);
            row.target_if_index = Some(target);
            row.target_if_name = Some(target_name);
            row.telemetry_eligible = true;
        }
    }

    fn port(&self, id: &str, index: i32) -> Option<&(String, Option<u64>)> {
        self.0.get(id)?.physical.get(&index)?.as_ref()
    }

    pub fn apply(&self, row: &mut RelationRow) {
        if row.stale || !row.active {
            return;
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
            }
            ("CANONICAL_TOPOLOGY", Some("direct-physical" | "direct")) if row.role.is_none() => {
                // Resolve both endpoint MACs before coalescing reciprocal reports.
                // The overlay still needs fresh rates on a globally exclusive port.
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
            }
            ("ATTACHED_TO", Some("direct-physical")) if row.role.is_none() => {
                row.telemetry_eligible = self.resolve_port(
                    &row.target_id,
                    row.target_if_name.as_deref(),
                    &mut row.target_if_index,
                );
            }
            ("HOSTED_ON", Some("hosted-virtual")) if row.role.is_none() => {
                let Some(Some((index, name))) = self
                    .0
                    .get(&row.target_id)
                    .and_then(|ports| ports.by_guest.get(&row.source_id))
                else {
                    return;
                };
                if row
                    .target_if_index
                    .is_none_or(|existing| existing == *index)
                    && row
                        .target_if_name
                        .as_ref()
                        .is_none_or(|existing| existing == name)
                {
                    row.target_if_index = Some(*index);
                    row.target_if_name = Some(name.clone());
                    row.telemetry_eligible = true;
                }
            }
            ("EGRESSES_TO", Some("external-egress")) => {
                let Some(name) = row.source_if_name.as_ref() else {
                    return;
                };
                let Some(&Some(index)) = self
                    .0
                    .get(&row.source_id)
                    .and_then(|ports| ports.by_name.get(name))
                else {
                    return;
                };
                if row.source_if_index.is_none_or(|existing| existing == index) {
                    row.source_if_index = Some(index);
                    row.telemetry_eligible = true;
                }
            }
            _ => {}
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

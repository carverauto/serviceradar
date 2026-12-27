use crate::manifest::SnapshotError;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::hash::{BuildHasherDefault, Hasher};
use std::net::IpAddr;

#[derive(Default)]
struct OuiU32Hasher(u64);

impl Hasher for OuiU32Hasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 = self.0.wrapping_mul(0x100_0000_01b3) ^ u64::from(b);
        }
    }
    #[inline]
    fn write_u32(&mut self, i: u32) {
        self.0 = u64::from(i).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
}

// ---------------------------------------------------------------------------
// 4. DeviceAttributionSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfirmedAddressEntry {
    pub partition: String,
    pub ip: String,
    pub device_uid: String,
    #[serde(default)]
    pub confirmed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentAttributionEntry {
    pub agent_id: String,
    pub device_uid: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InterfaceMetadataEntry {
    pub device_uid: String,
    pub if_index: i64,
    #[serde(default)]
    pub recent: bool,
    #[serde(default)]
    pub if_name: Option<String>,
    #[serde(default)]
    pub if_descr: Option<String>,
    #[serde(default)]
    pub if_alias: Option<String>,
    #[serde(default)]
    pub speed_bps: Option<u64>,
    #[serde(default)]
    pub mac: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PluginAssignmentEntry {
    pub assignment_id: String,
    pub agent_id: String,
    #[serde(default)]
    pub device_uid: Option<String>,
    pub plugin_name: String,
    #[serde(default)]
    pub partition: String,
    #[serde(default)]
    pub sources: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawDeviceAttributionSnapshot {
    #[serde(default)]
    pub addresses: Vec<ConfirmedAddressEntry>,
    #[serde(default)]
    pub agents: Vec<AgentAttributionEntry>,
    #[serde(default)]
    pub interfaces: Vec<InterfaceMetadataEntry>,
    #[serde(default)]
    pub plugin_assignments: Vec<PluginAssignmentEntry>,
    #[serde(default)]
    pub identifiers: HashMap<String, HashMap<String, String>>,
}

#[derive(Debug, Clone)]
enum AddressMatch {
    Unique(String),
    Ambiguous,
}

/// O(1) lookup tables for device attribution built strictly from confirmed addresses.
///
/// Unconfirmed address entries are ignored. If two distinct `device_uid`s share the
/// same confirmed `(partition, ip)`, the entry becomes ambiguous and lookups return `None`.
#[derive(Debug, Clone, Default)]
pub struct DeviceAttributionSnapshot {
    confirmed_ips: HashMap<String, HashMap<IpAddr, AddressMatch>>,
    agents: HashMap<String, String>,
    interfaces: HashMap<String, HashMap<i64, InterfaceMetadataEntry>>,
    identifiers: HashMap<String, HashMap<String, String>>,
    plugin_assignments: HashMap<String, PluginAssignmentEntry>,
}

impl DeviceAttributionSnapshot {
    pub fn from_raw(raw: RawDeviceAttributionSnapshot) -> Result<Self, SnapshotError> {
        let mut confirmed_ips: HashMap<String, HashMap<IpAddr, AddressMatch>> = HashMap::new();
        for entry in raw.addresses {
            if !entry.confirmed {
                continue;
            }
            let ip: IpAddr = entry.ip.parse().map_err(|err| SnapshotError::Build {
                name: "device_attribution".to_string(),
                version: 0,
                reason: format!("invalid ip '{}': {err}", entry.ip),
            })?;
            let by_ip = confirmed_ips.entry(entry.partition).or_default();
            match by_ip.get_mut(&ip) {
                None => {
                    by_ip.insert(ip, AddressMatch::Unique(entry.device_uid));
                }
                Some(slot) => {
                    let is_conflict = matches!(
                        slot,
                        AddressMatch::Unique(existing) if *existing != entry.device_uid
                    );
                    if is_conflict {
                        *slot = AddressMatch::Ambiguous;
                    }
                }
            }
        }

        let mut agents = HashMap::with_capacity(raw.agents.len());
        for entry in raw.agents {
            agents.insert(entry.agent_id, entry.device_uid);
        }

        let mut interfaces: HashMap<String, HashMap<i64, InterfaceMetadataEntry>> = HashMap::new();
        for entry in raw.interfaces {
            let if_index = entry.if_index;
            interfaces
                .entry(entry.device_uid.clone())
                .or_default()
                .insert(if_index, entry);
        }

        let mut plugin_assignments = HashMap::with_capacity(raw.plugin_assignments.len());
        for entry in raw.plugin_assignments {
            plugin_assignments.insert(entry.assignment_id.clone(), entry);
        }

        Ok(Self {
            identifiers: raw.identifiers,
            confirmed_ips,
            agents,
            interfaces,
            plugin_assignments,
        })
    }

    /// O(1) zero-allocation lookup by `(partition, ip)` against unique confirmed device addresses only.
    pub fn device_by_confirmed_ip(&self, partition: &str, ip: IpAddr) -> Option<&str> {
        match self.confirmed_ips.get(partition).and_then(|m| m.get(&ip)) {
            Some(AddressMatch::Unique(uid)) => Some(uid.as_str()),
            Some(AddressMatch::Ambiguous) | None => None,
        }
    }

    pub fn device_by_confirmed_ip_str(&self, partition: &str, ip: &str) -> Option<&str> {
        let parsed: IpAddr = ip.parse().ok()?;
        self.device_by_confirmed_ip(partition, parsed)
    }

    pub fn device_by_agent_id(&self, agent_id: &str) -> Option<&str> {
        self.agents.get(agent_id).map(String::as_str)
    }

    /// O(1) zero-allocation lookup by `(device_uid, if_index)`.
    pub fn interface_metadata(
        &self,
        device_uid: &str,
        if_index: i64,
    ) -> Option<&InterfaceMetadataEntry> {
        self.interfaces
            .get(device_uid)
            .and_then(|m| m.get(&if_index))
    }

    pub fn plugin_device(
        &self,
        assignment: &str,
        agent: &str,
        partition: &str,
        reference: &str,
    ) -> Option<&str> {
        let (source, id) = reference.split_once(':')?;
        if source == "sr"
            || source.is_empty()
            || id.is_empty()
            || agent.is_empty()
            || partition.is_empty()
        {
            return None;
        }
        let entry = self.plugin_assignment(assignment)?;
        if entry.agent_id != agent
            || entry.partition != partition
            || !entry.sources.iter().any(|s| s == source)
        {
            return None;
        }
        self.identifiers
            .get(partition)?
            .get(reference)
            .map(String::as_str)
    }

    pub fn plugin_assignment(&self, assignment_id: &str) -> Option<&PluginAssignmentEntry> {
        self.plugin_assignments.get(assignment_id)
    }

    pub fn recent_interface(&self, device: &str, name: &str) -> Option<i32> {
        if name.is_empty() {
            return None;
        }
        let mut matches =
            self.interfaces.get(device)?.values().filter(|row| {
                row.recent && row.if_index > 0 && row.if_name.as_deref() == Some(name)
            });
        let index = i32::try_from(matches.next()?.if_index).ok()?;
        matches.next().is_none().then_some(index)
    }
}

// ---------------------------------------------------------------------------
// 5. OuiTableSnapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawOuiTableSnapshot {
    #[serde(default)]
    pub entries: BTreeMap<String, String>,
}

/// O(1) lookup table mapping 24-bit IEEE OUI prefixes (`u32`) to vendor names.
#[derive(Debug, Clone, Default)]
pub struct OuiTableSnapshot {
    entries: HashMap<u32, String, BuildHasherDefault<OuiU32Hasher>>,
}

impl OuiTableSnapshot {
    pub fn from_raw(raw: RawOuiTableSnapshot) -> Result<Self, SnapshotError> {
        let mut entries =
            HashMap::with_capacity_and_hasher(raw.entries.len(), BuildHasherDefault::default());
        for (prefix_str, vendor) in raw.entries {
            let oui = Self::parse_oui_prefix(&prefix_str).ok_or_else(|| SnapshotError::Build {
                name: "oui_table".to_string(),
                version: 0,
                reason: format!("invalid OUI prefix '{prefix_str}'"),
            })?;
            entries.insert(oui, vendor);
        }
        Ok(Self { entries })
    }

    /// Parses a 24-bit OUI string such as `"00:1A:2B"`, `"00-1A-2B"`, or `"001a2b"`.
    pub fn parse_oui_prefix(raw: &str) -> Option<u32> {
        let mut digits = [0u8; 6];
        let mut count = 0;
        for b in raw.bytes() {
            if matches!(b, b':' | b'-' | b'.') {
                continue;
            }
            if !b.is_ascii_hexdigit() || count >= 6 {
                return None;
            }
            digits[count] = b;
            count += 1;
        }
        if count != 6 {
            return None;
        }
        let s = std::str::from_utf8(&digits).ok()?;
        u32::from_str_radix(s, 16).ok().map(|v| v & 0x00FF_FFFF)
    }

    /// Extracts the first 24-bit OUI prefix from a MAC address string.
    pub fn parse_mac_oui(mac: &str) -> Option<u32> {
        let mut digits = [0u8; 6];
        let mut count = 0;
        for b in mac.bytes() {
            if matches!(b, b':' | b'-' | b'.') {
                continue;
            }
            if !b.is_ascii_hexdigit() {
                return None;
            }
            if count < 6 {
                digits[count] = b;
            }
            count += 1;
        }
        if count < 6 {
            return None;
        }
        let s = std::str::from_utf8(&digits).ok()?;
        u32::from_str_radix(s, 16).ok().map(|v| v & 0x00FF_FFFF)
    }

    #[inline]
    pub fn vendor_for_oui(&self, oui: u32) -> Option<&str> {
        self.entries.get(&(oui & 0x00FF_FFFF)).map(String::as_str)
    }

    pub fn vendor_for_mac(&self, mac: &str) -> Option<&str> {
        let oui = Self::parse_mac_oui(mac)?;
        self.vendor_for_oui(oui)
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

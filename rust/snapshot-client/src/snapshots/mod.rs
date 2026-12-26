mod attribution_oui;
mod network_edge;
mod settings_rules;

pub use self::attribution_oui::*;
pub use self::network_edge::*;
pub use self::settings_rules::*;

use crate::manifest::SnapshotError;
use serde::{Deserialize, Serialize};
use std::net::IpAddr;

// ---------------------------------------------------------------------------
// 6. FlowAppRulesSnapshot & shared CIDR/Trie helpers
// ---------------------------------------------------------------------------

/// Pre-parsed IPv4 or IPv6 CIDR prefix for allocation-free matching.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CidrPrefix {
    V4 {
        network: u32,
        mask: u32,
        prefix_len: u8,
    },
    V6 {
        network: u128,
        mask: u128,
        prefix_len: u8,
    },
}

impl CidrPrefix {
    pub fn parse(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        let (addr_str, len_str) = match trimmed.split_once('/') {
            Some((a, l)) => (a, Some(l)),
            None => (trimmed, None),
        };
        let ip: IpAddr = addr_str
            .parse()
            .map_err(|err| format!("invalid IP in CIDR '{raw}': {err}"))?;
        match ip {
            IpAddr::V4(v4) => {
                let prefix_len: u8 = match len_str {
                    Some(l) => l
                        .parse()
                        .map_err(|err| format!("invalid prefix length in '{raw}': {err}"))?,
                    None => 32,
                };
                if prefix_len > 32 {
                    return Err(format!("IPv4 prefix length out of range in '{raw}'"));
                }
                let mask = if prefix_len == 0 {
                    0
                } else {
                    u32::MAX << (32 - prefix_len)
                };
                Ok(Self::V4 {
                    network: u32::from(v4) & mask,
                    mask,
                    prefix_len,
                })
            }
            IpAddr::V6(v6) => {
                let prefix_len: u8 = match len_str {
                    Some(l) => l
                        .parse()
                        .map_err(|err| format!("invalid prefix length in '{raw}': {err}"))?,
                    None => 128,
                };
                if prefix_len > 128 {
                    return Err(format!("IPv6 prefix length out of range in '{raw}'"));
                }
                let mask = if prefix_len == 0 {
                    0
                } else {
                    u128::MAX << (128 - prefix_len)
                };
                Ok(Self::V6 {
                    network: u128::from(v6) & mask,
                    mask,
                    prefix_len,
                })
            }
        }
    }

    pub fn matches(&self, ip: IpAddr) -> bool {
        match (*self, ip) {
            (Self::V4 { network, mask, .. }, IpAddr::V4(v4)) => (u32::from(v4) & mask) == network,
            (Self::V6 { network, mask, .. }, IpAddr::V6(v6)) => (u128::from(v6) & mask) == network,
            _ => false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RawFlowAppRule {
    pub name: String,
    pub app_name: String,
    #[serde(default)]
    pub priority: i32,
    #[serde(default)]
    pub protocol: Option<u8>,
    #[serde(default)]
    pub port_start: Option<u16>,
    #[serde(default)]
    pub port_end: Option<u16>,
    #[serde(default)]
    pub src_cidr: Option<String>,
    #[serde(default)]
    pub dst_cidr: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RawFlowAppRulesSnapshot {
    #[serde(default)]
    pub rules: Vec<RawFlowAppRule>,
}

#[derive(Debug, Clone)]
pub struct FlowAppRule {
    pub name: String,
    pub app_name: String,
    pub priority: i32,
    pub protocol: Option<u8>,
    pub port_start: Option<u16>,
    pub port_end: Option<u16>,
    pub src_cidr: Option<CidrPrefix>,
    pub dst_cidr: Option<CidrPrefix>,
}

impl FlowAppRule {
    pub fn matches(&self, protocol: u8, src_ip: IpAddr, dst_ip: IpAddr, dst_port: u16) -> bool {
        if let Some(expected_proto) = self.protocol
            && protocol != expected_proto
        {
            return false;
        }
        if let Some(start) = self.port_start {
            let end = self.port_end.unwrap_or(start);
            if dst_port < start || dst_port > end {
                return false;
            }
        } else if let Some(end) = self.port_end
            && dst_port > end
        {
            return false;
        }
        if let Some(cidr) = &self.src_cidr
            && !cidr.matches(src_ip)
        {
            return false;
        }
        if let Some(cidr) = &self.dst_cidr
            && !cidr.matches(dst_ip)
        {
            return false;
        }
        true
    }
}

/// Pre-parsed flow application classification rules sorted by descending priority.
#[derive(Debug, Clone, Default)]
pub struct FlowAppRulesSnapshot {
    rules: Vec<FlowAppRule>,
}

impl FlowAppRulesSnapshot {
    pub fn from_raw(raw: RawFlowAppRulesSnapshot) -> Result<Self, SnapshotError> {
        let mut rules = Vec::with_capacity(raw.rules.len());
        for rule in raw.rules {
            let src_cidr =
                match rule.src_cidr {
                    Some(ref raw_cidr) => Some(CidrPrefix::parse(raw_cidr).map_err(|reason| {
                        SnapshotError::Build {
                            name: "flow_app_rules".to_string(),
                            version: 0,
                            reason,
                        }
                    })?),
                    None => None,
                };
            let dst_cidr =
                match rule.dst_cidr {
                    Some(ref raw_cidr) => Some(CidrPrefix::parse(raw_cidr).map_err(|reason| {
                        SnapshotError::Build {
                            name: "flow_app_rules".to_string(),
                            version: 0,
                            reason,
                        }
                    })?),
                    None => None,
                };
            rules.push(FlowAppRule {
                name: rule.name,
                app_name: rule.app_name,
                priority: rule.priority,
                protocol: rule.protocol,
                port_start: rule.port_start,
                port_end: rule.port_end,
                src_cidr,
                dst_cidr,
            });
        }
        // Higher priority wins; preserve input order on ties.
        rules.sort_by_key(|a| std::cmp::Reverse(a.priority));
        Ok(Self { rules })
    }

    pub fn rules(&self) -> &[FlowAppRule] {
        &self.rules
    }

    pub fn classify(
        &self,
        protocol: u8,
        src_ip: IpAddr,
        dst_ip: IpAddr,
        dst_port: u16,
    ) -> Option<&str> {
        self.rules
            .iter()
            .find(|rule| rule.matches(protocol, src_ip, dst_ip, dst_port))
            .map(|rule| rule.app_name.as_str())
    }
}

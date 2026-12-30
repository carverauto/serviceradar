mod anomaly_config;
mod attribution_oui;
mod network_edge;
mod settings_rules;

pub use self::anomaly_config::*;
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

    #[inline]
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
    pub dst_port: Option<u16>,
    #[serde(default)]
    pub src_port: Option<u16>,
    pub partition: Option<String>,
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
    pub dst_port: Option<u16>,
    pub src_port: Option<u16>,
    pub partition: Option<String>,
    pub src_cidr: Option<CidrPrefix>,
    pub dst_cidr: Option<CidrPrefix>,
}

impl FlowAppRule {
    fn rank(&self) -> (i32, usize) {
        let fields = [
            self.protocol.is_some(),
            self.src_port.is_some(),
            self.dst_port.is_some(),
            self.src_cidr.is_some(),
            self.dst_cidr.is_some(),
        ];
        (self.priority, fields.into_iter().filter(|v| *v).count())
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
                dst_port: rule.dst_port,
                src_port: rule.src_port,
                partition: rule.partition,
                src_cidr,
                dst_cidr,
            });
        }
        rules.sort_by(|a, b| b.rank().cmp(&a.rank()).then_with(|| a.name.cmp(&b.name)));
        Ok(Self { rules })
    }

    pub fn rules(&self) -> &[FlowAppRule] {
        &self.rules
    }

    #[inline]
    pub fn classify(
        &self,
        partition: &str,
        protocol: Option<u8>,
        src_ip: Option<IpAddr>,
        dst_ip: Option<IpAddr>,
        src_port: Option<u16>,
        dst_port: Option<u16>,
    ) -> &str {
        if let Some(rule) = self
            .rules
            .iter()
            .find(|r| {
                r.partition.as_deref().is_none_or(|p| p == partition)
                    && r.protocol.is_none_or(|p| Some(p) == protocol)
                    && r.src_port.is_none_or(|p| Some(p) == src_port)
                    && r.dst_port.is_none_or(|p| Some(p) == dst_port)
                    && r.src_cidr
                        .as_ref()
                        .is_none_or(|c| src_ip.is_some_and(|ip| c.matches(ip)))
                    && r.dst_cidr
                        .as_ref()
                        .is_none_or(|c| dst_ip.is_some_and(|ip| c.matches(ip)))
            })
            .filter(|r| !r.app_name.is_empty())
        {
            return &rule.app_name;
        }
        match (protocol, dst_port) {
            (Some(6), Some(443)) => "https",
            (Some(6), Some(80)) => "http",
            (Some(6), Some(22)) => "ssh",
            (_, Some(53)) => "dns",
            (_, Some(123)) => "ntp",
            (Some(6), Some(25)) => "smtp",
            (Some(6), Some(465)) => "smtp",
            (Some(6), Some(587)) => "smtp",
            (Some(6), Some(143)) => "imap",
            (Some(6), Some(993)) => "imap",
            (Some(6), Some(110)) => "pop3",
            (Some(6), Some(995)) => "pop3",
            (Some(6), Some(3389)) => "rdp",
            (Some(6), Some(5432)) => "postgres",
            (Some(6), Some(3306)) => "mysql",
            (Some(6), Some(6379)) => "redis",
            (Some(6), Some(27_017)) => "mongodb",
            (Some(6), Some(9200)) => "elasticsearch",
            _ => "unknown",
        }
    }
}

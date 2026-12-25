use std::path::Path;

use anyhow::{Context, Result};
use aya::{Ebpf, EbpfLoader};

use crate::{
    config::{Config, MAX_FLOW_TO_PID_MAX_ENTRIES, MAX_SOCKET_TO_PID_MAX_ENTRIES},
    lifecycle::DEFAULT_BPF_PIN_DIR,
};

pub const FLOW_TABLE_MAP: &str = "flow_table";
pub const FLOW_TO_PID_MAP: &str = "flow_to_pid";
pub const SOCKET_TO_PID_MAP: &str = "socket_to_pid";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NetprobeMapMaxEntries {
    pub flow_table: u32,
    pub flow_to_pid: u32,
    pub socket_to_pid: u32,
}

impl NetprobeMapMaxEntries {
    pub fn from_config(config: &Config) -> Self {
        Self {
            flow_table: config.effective_flow_table_max_entries(),
            flow_to_pid: config.effective_flow_to_pid_max_entries(),
            socket_to_pid: config.effective_socket_to_pid_max_entries(),
        }
    }

    pub fn as_pairs(&self) -> [(&'static str, u32); 3] {
        [
            (FLOW_TABLE_MAP, self.flow_table),
            (FLOW_TO_PID_MAP, self.flow_to_pid),
            (SOCKET_TO_PID_MAP, self.socket_to_pid),
        ]
    }
}

pub fn load_netprobe_ebpf(object_path: &Path, config: &Config) -> Result<Ebpf> {
    if config.flow_to_pid_max_entries > MAX_FLOW_TO_PID_MAX_ENTRIES {
        log::warn!(
            "configured {FLOW_TO_PID_MAP} max_entries={} exceeds object ceiling {}; clamping to {}",
            config.flow_to_pid_max_entries,
            MAX_FLOW_TO_PID_MAX_ENTRIES,
            MAX_FLOW_TO_PID_MAX_ENTRIES,
        );
    }
    if config.socket_to_pid_max_entries > MAX_SOCKET_TO_PID_MAX_ENTRIES {
        log::warn!(
            "configured {SOCKET_TO_PID_MAP} max_entries={} exceeds object ceiling {}; clamping to {}",
            config.socket_to_pid_max_entries,
            MAX_SOCKET_TO_PID_MAX_ENTRIES,
            MAX_SOCKET_TO_PID_MAX_ENTRIES,
        );
    }

    let map_sizes = NetprobeMapMaxEntries::from_config(config);
    let ebpf = EbpfLoader::new()
        .map_pin_path(DEFAULT_BPF_PIN_DIR)
        .set_max_entries(FLOW_TABLE_MAP, map_sizes.flow_table)
        .set_max_entries(FLOW_TO_PID_MAP, map_sizes.flow_to_pid)
        .set_max_entries(SOCKET_TO_PID_MAP, map_sizes.socket_to_pid)
        .load_file(object_path)
        .with_context(|| {
            format!(
                "load netprobe eBPF object from {} with {FLOW_TABLE_MAP} max_entries={}, {FLOW_TO_PID_MAP} max_entries={}, {SOCKET_TO_PID_MAP} max_entries={}",
                object_path.display(),
                map_sizes.flow_table,
                map_sizes.flow_to_pid,
                map_sizes.socket_to_pid,
            )
        })?;

    for (map_name, max_entries) in map_sizes.as_pairs() {
        anyhow::ensure!(
            ebpf.map(map_name).is_some(),
            "netprobe eBPF object {} is missing expected map {map_name} (configured max_entries={max_entries})",
            object_path.display(),
        );
    }

    Ok(ebpf)
}

#[cfg(test)]
mod tests {
    use super::{FLOW_TABLE_MAP, FLOW_TO_PID_MAP, NetprobeMapMaxEntries, SOCKET_TO_PID_MAP};
    use crate::config::{
        Config, DEFAULT_FLOW_TO_PID_MAX_ENTRIES, DEFAULT_SOCKET_TO_PID_MAX_ENTRIES,
        FLOW_TABLE_ENTRIES_PER_INTERFACE, MAX_FLOW_TO_PID_MAX_ENTRIES,
        MAX_SOCKET_TO_PID_MAX_ENTRIES,
    };

    #[test]
    fn default_config_uses_bounded_pid_map_sizes() {
        let config = Config {
            capture_interfaces: vec!["eth0".to_string(), "eth1".to_string()],
            ..Default::default()
        };

        let sizes = NetprobeMapMaxEntries::from_config(&config);

        assert_eq!(
            sizes,
            NetprobeMapMaxEntries {
                flow_table: FLOW_TABLE_ENTRIES_PER_INTERFACE * 2,
                flow_to_pid: DEFAULT_FLOW_TO_PID_MAX_ENTRIES,
                socket_to_pid: DEFAULT_SOCKET_TO_PID_MAX_ENTRIES,
            }
        );
        assert_eq!(
            sizes.as_pairs(),
            [
                (FLOW_TABLE_MAP, FLOW_TABLE_ENTRIES_PER_INTERFACE * 2),
                (FLOW_TO_PID_MAP, DEFAULT_FLOW_TO_PID_MAX_ENTRIES),
                (SOCKET_TO_PID_MAP, DEFAULT_SOCKET_TO_PID_MAX_ENTRIES),
            ]
        );
    }

    #[test]
    fn custom_and_clamped_values_propagate_to_map_pairs() {
        let config = Config {
            flow_table_max_entries: 100_000,
            flow_to_pid_max_entries: 131_072,
            socket_to_pid_max_entries: MAX_SOCKET_TO_PID_MAX_ENTRIES + 500,
            ..Default::default()
        };

        let sizes = NetprobeMapMaxEntries::from_config(&config);

        assert_eq!(
            sizes.as_pairs(),
            [
                (FLOW_TABLE_MAP, 100_000),
                (FLOW_TO_PID_MAP, 131_072),
                (SOCKET_TO_PID_MAP, MAX_SOCKET_TO_PID_MAX_ENTRIES),
            ]
        );

        let clamped_flow = Config {
            flow_to_pid_max_entries: u32::MAX,
            ..Default::default()
        };
        assert_eq!(
            NetprobeMapMaxEntries::from_config(&clamped_flow).flow_to_pid,
            MAX_FLOW_TO_PID_MAX_ENTRIES
        );
    }
}

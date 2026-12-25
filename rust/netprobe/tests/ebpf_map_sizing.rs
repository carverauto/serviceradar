//! Acceptance tests for bounded `flow_to_pid` and `socket_to_pid` eBPF map sizing (#3890).
//!
//! Exercises:
//! 1. Public `serviceradar_netprobe::config` JSON defaults, pure sizing, and ceiling clamping.
//! 2. `CapturePlan::capture_config` propagation of PID map capacities.
//! 3. Linux `ebpf_loader::NetprobeMapMaxEntries` map-pair contract.
//! 4. Shipped `netprobe_ebpf.o` ELF map symbols and compile-time ceilings (`#[ignore]`).
//! 5. Shipped `netprobe` binary CLI flag and `SERVICERADAR_NETPROBE_*` env var acceptance (`#[ignore]`).

use serviceradar_netprobe::{
    capture_plan::CapturePlan,
    config::{
        Config, DEFAULT_FLOW_TO_PID_MAX_ENTRIES, DEFAULT_SOCKET_TO_PID_MAX_ENTRIES,
        FLOW_TABLE_ENTRIES_PER_INTERFACE, MAX_FLOW_TO_PID_MAX_ENTRIES,
        MAX_SOCKET_TO_PID_MAX_ENTRIES, effective_flow_to_pid_max_entries,
        effective_socket_to_pid_max_entries,
    },
};

#[test]
fn json_defaults_and_interface_independence_for_pid_maps() {
    let cases = [
        ("empty json", "{}", 0usize, 65_536, 65_536, 65_536),
        (
            "legacy json with 1 interface",
            r#"{"enabled":true,"capture_interfaces":["eth-test0"]}"#,
            1,
            65_536,
            65_536,
            65_536,
        ),
        (
            "legacy json with 4 interfaces",
            r#"{"enabled":true,"capture_interfaces":["eth-test0","eth-test1","eth-test2","eth-test3"]}"#,
            4,
            FLOW_TABLE_ENTRIES_PER_INTERFACE * 4,
            65_536,
            65_536,
        ),
        (
            "explicit pid map overrides",
            r#"{"capture_interfaces":["eth-test0","eth-test1"],"flow_to_pid_max_entries":32768,"socket_to_pid_max_entries":131072}"#,
            2,
            FLOW_TABLE_ENTRIES_PER_INTERFACE * 2,
            32_768,
            131_072,
        ),
        (
            "over-ceiling json overrides clamp",
            r#"{"flow_to_pid_max_entries":2000000,"socket_to_pid_max_entries":4294967295}"#,
            0,
            65_536,
            MAX_FLOW_TO_PID_MAX_ENTRIES,
            MAX_SOCKET_TO_PID_MAX_ENTRIES,
        ),
    ];

    for (label, json, expected_ifaces, expected_flow_table, expected_flow_pid, expected_sock_pid) in
        cases
    {
        let config: Config =
            serde_json::from_str(json).unwrap_or_else(|e| panic!("{label}: invalid json: {e}"));
        assert_eq!(config.capture_interfaces.len(), expected_ifaces, "{label}");
        assert_eq!(
            config.effective_flow_table_max_entries(),
            expected_flow_table,
            "{label}"
        );
        assert_eq!(
            config.effective_flow_to_pid_max_entries(),
            expected_flow_pid,
            "{label}"
        );
        assert_eq!(
            config.effective_socket_to_pid_max_entries(),
            expected_sock_pid,
            "{label}"
        );
    }

    let default_cfg: Config = serde_json::from_str("{}").unwrap();
    assert_eq!(default_cfg.flow_to_pid_max_entries, 0);
    assert_eq!(default_cfg.socket_to_pid_max_entries, 0);
    assert_eq!(
        default_cfg.effective_flow_to_pid_max_entries(),
        DEFAULT_FLOW_TO_PID_MAX_ENTRIES
    );
    assert_eq!(
        default_cfg.effective_socket_to_pid_max_entries(),
        DEFAULT_SOCKET_TO_PID_MAX_ENTRIES
    );
}

#[test]
fn pid_map_sizing_and_clamping_boundaries() {
    let cases = [
        (0u32, DEFAULT_FLOW_TO_PID_MAX_ENTRIES),
        (1, 1),
        (32_768, 32_768),
        (1_048_576, 1_048_576),
        (1_048_577, 1_048_576),
        (u32::MAX, 1_048_576),
    ];

    for (configured, expected) in cases {
        assert_eq!(
            effective_flow_to_pid_max_entries(configured),
            expected,
            "flow_to_pid configured={configured}"
        );
        assert_eq!(
            effective_socket_to_pid_max_entries(configured),
            expected,
            "socket_to_pid configured={configured}"
        );

        let cfg = Config {
            flow_to_pid_max_entries: configured,
            socket_to_pid_max_entries: configured,
            ..Config::default()
        };
        assert_eq!(cfg.effective_flow_to_pid_max_entries(), expected);
        assert_eq!(cfg.effective_socket_to_pid_max_entries(), expected);
    }
}

#[test]
fn capture_plan_propagates_pid_map_capacities() {
    let host = vec!["eth-test1".to_string()];
    let requested = vec!["eth-test0".to_string(), "eth-test1".to_string()];
    let plan = CapturePlan::new(&requested, Some(&host));

    let cases = [
        (0u32, 0u32, 65_536u32, 65_536u32),
        (32_768, 262_144, 32_768, 262_144),
        (
            2_000_000,
            u32::MAX,
            MAX_FLOW_TO_PID_MAX_ENTRIES,
            MAX_SOCKET_TO_PID_MAX_ENTRIES,
        ),
    ];

    for (flow_pid, sock_pid, eff_flow_pid, eff_sock_pid) in cases {
        let config = Config {
            capture_interfaces: requested.clone(),
            flow_to_pid_max_entries: flow_pid,
            socket_to_pid_max_entries: sock_pid,
            ..Config::default()
        };

        let capture = plan.capture_config(&config);
        assert_eq!(capture.capture_interfaces, vec!["eth-test1".to_string()]);
        assert_eq!(
            capture.effective_flow_table_max_entries(),
            FLOW_TABLE_ENTRIES_PER_INTERFACE * 2
        );
        assert_eq!(capture.flow_to_pid_max_entries, flow_pid);
        assert_eq!(capture.socket_to_pid_max_entries, sock_pid);
        assert_eq!(capture.effective_flow_to_pid_max_entries(), eff_flow_pid);
        assert_eq!(capture.effective_socket_to_pid_max_entries(), eff_sock_pid);
    }
}

#[cfg(target_os = "linux")]
mod linux_tests {
    use std::{
        collections::HashMap,
        fs::{self, File},
        os::unix::net::UnixStream,
        path::{Path, PathBuf},
        process::{Command, Stdio},
        thread,
        time::{Duration, Instant},
    };

    use nix::{
        sys::signal::{Signal, kill},
        unistd::Pid,
    };
    use serviceradar_netprobe::{
        config::{
            Config, DEFAULT_FLOW_TO_PID_MAX_ENTRIES, DEFAULT_SOCKET_TO_PID_MAX_ENTRIES,
            FLOW_TABLE_ENTRIES_PER_INTERFACE, MAX_FLOW_TO_PID_MAX_ENTRIES,
            MAX_SOCKET_TO_PID_MAX_ENTRIES,
        },
        ebpf_loader::{
            FLOW_TABLE_MAP, FLOW_TO_PID_MAP, NetprobeMapMaxEntries, SOCKET_TO_PID_MAP,
            load_netprobe_ebpf,
        },
    };

    const SHT_SYMTAB: u32 = 2;
    const SHT_STRTAB: u32 = 3;
    const FLOW_TO_PID_ENV: &str = "SERVICERADAR_NETPROBE_FLOW_TO_PID_MAX_ENTRIES";
    const SOCKET_TO_PID_ENV: &str = "SERVICERADAR_NETPROBE_SOCKET_TO_PID_MAX_ENTRIES";

    #[test]
    fn ebpf_loader_map_pairs_match_contract() {
        let cases = [
            (
                "default config with 2 interfaces",
                Config {
                    capture_interfaces: vec!["eth-test0".to_string(), "eth-test1".to_string()],
                    ..Config::default()
                },
                [
                    (FLOW_TABLE_MAP, FLOW_TABLE_ENTRIES_PER_INTERFACE * 2),
                    (FLOW_TO_PID_MAP, DEFAULT_FLOW_TO_PID_MAX_ENTRIES),
                    (SOCKET_TO_PID_MAP, DEFAULT_SOCKET_TO_PID_MAX_ENTRIES),
                ],
            ),
            (
                "custom config",
                Config {
                    flow_table_max_entries: 100_000,
                    flow_to_pid_max_entries: 32_768,
                    socket_to_pid_max_entries: 262_144,
                    ..Config::default()
                },
                [
                    (FLOW_TABLE_MAP, 100_000),
                    (FLOW_TO_PID_MAP, 32_768),
                    (SOCKET_TO_PID_MAP, 262_144),
                ],
            ),
            (
                "over-ceiling clamped config",
                Config {
                    flow_table_max_entries: 131_072,
                    flow_to_pid_max_entries: MAX_FLOW_TO_PID_MAX_ENTRIES + 1,
                    socket_to_pid_max_entries: u32::MAX,
                    ..Config::default()
                },
                [
                    (FLOW_TABLE_MAP, 131_072),
                    (FLOW_TO_PID_MAP, MAX_FLOW_TO_PID_MAX_ENTRIES),
                    (SOCKET_TO_PID_MAP, MAX_SOCKET_TO_PID_MAX_ENTRIES),
                ],
            ),
        ];

        for (label, config, expected_pairs) in cases {
            let map_sizes = NetprobeMapMaxEntries::from_config(&config);
            assert_eq!(map_sizes.as_pairs(), expected_pairs, "{label}");
        }
    }

    fn resolve_bazel_path(env_var: &str) -> PathBuf {
        let raw = std::env::var(env_var)
            .unwrap_or_else(|_| panic!("{env_var} must be set by the Bazel test target"));
        let direct = PathBuf::from(&raw);
        if direct.exists() {
            return direct;
        }
        if let (Ok(srcdir), Ok(workspace)) = (
            std::env::var("TEST_SRCDIR"),
            std::env::var("TEST_WORKSPACE"),
        ) {
            let runfile = PathBuf::from(srcdir).join(workspace).join(&raw);
            if runfile.exists() {
                return runfile;
            }
        }
        direct
    }

    fn u16_at(b: &[u8], at: usize) -> u16 {
        u16::from_le_bytes([b[at], b[at + 1]])
    }

    fn u32_at(b: &[u8], at: usize) -> u32 {
        u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
    }

    fn u64_at(b: &[u8], at: usize) -> u64 {
        let mut raw = [0u8; 8];
        raw.copy_from_slice(&b[at..at + 8]);
        u64::from_le_bytes(raw)
    }

    fn cstr(strtab: &[u8], at: usize) -> String {
        let end = strtab[at..]
            .iter()
            .position(|&c| c == 0)
            .map(|n| at + n)
            .unwrap_or(strtab.len());
        String::from_utf8_lossy(&strtab[at..end]).into_owned()
    }

    /// Reads map definitions from the compiled ELF64 `maps` section.
    ///
    /// Returns `map_name -> Some(max_entries)` when the symbol lies in a legacy
    /// `maps` section with a `bpf_map_def` (>= 16 bytes, `max_entries` at +12).
    fn parse_elf_maps(elf: &[u8]) -> HashMap<String, Option<u32>> {
        assert!(
            elf.len() >= 64 && &elf[0..4] == b"\x7fELF",
            "expected ELF object"
        );
        assert!(
            elf[4] == 2 && elf[5] == 1,
            "expected little-endian ELF64 object"
        );

        let shoff = u64_at(elf, 0x28) as usize;
        let shentsize = u16_at(elf, 0x3a) as usize;
        let shnum = u16_at(elf, 0x3c) as usize;
        let shstrndx = u16_at(elf, 0x3e) as usize;
        assert!(
            shentsize >= 64 && shoff + shnum * shentsize <= elf.len(),
            "section header table out of bounds"
        );

        struct Section {
            name: String,
            kind: u32,
            offset: u64,
            size: u64,
            link: u32,
            entsize: u64,
        }

        let mut sections: Vec<Section> = (0..shnum)
            .map(|index| {
                let at = shoff + index * shentsize;
                Section {
                    name: String::new(),
                    kind: u32_at(elf, at + 4),
                    offset: u64_at(elf, at + 24),
                    size: u64_at(elf, at + 32),
                    link: u32_at(elf, at + 40),
                    entsize: u64_at(elf, at + 56),
                }
            })
            .collect();

        let shstr = &sections[shstrndx];
        let shstrtab = &elf[shstr.offset as usize..(shstr.offset + shstr.size) as usize];
        for (index, section) in sections.iter_mut().enumerate() {
            let name_at = u32_at(elf, shoff + index * shentsize) as usize;
            section.name = cstr(shstrtab, name_at);
        }

        let symtab = sections
            .iter()
            .find(|s| s.kind == SHT_SYMTAB)
            .expect("eBPF object must have a symbol table");
        let strtab = sections
            .get(symtab.link as usize)
            .filter(|s| s.kind == SHT_STRTAB)
            .expect("symbol table must reference a string table");
        let strings = &elf[strtab.offset as usize..(strtab.offset + strtab.size) as usize];

        let entsize = if symtab.entsize == 0 {
            24
        } else {
            symtab.entsize as usize
        };
        let count = symtab.size as usize / entsize;
        let mut maps = HashMap::new();
        for index in 0..count {
            let at = symtab.offset as usize + index * entsize;
            let name = cstr(strings, u32_at(elf, at) as usize);
            let shndx = u16_at(elf, at + 6) as usize;
            let value = u64_at(elf, at + 8);
            let size = u64_at(elf, at + 16);
            if name.is_empty() || shndx == 0 || shndx >= sections.len() {
                continue;
            }
            let section = &sections[shndx];
            if section.name != "maps" && section.name != ".maps" {
                continue;
            }
            let max_entries = if section.name == "maps" && size >= 16 {
                let def_at = (section.offset + value) as usize;
                Some(u32_at(elf, def_at + 12))
            } else {
                None
            };
            maps.insert(name, max_entries);
        }
        maps
    }

    #[test]
    #[ignore = "needs the built netprobe_ebpf.o; run //rust/netprobe:ebpf_map_sizing_test"]
    fn shipped_ebpf_object_exposes_expected_maps_and_ceilings() {
        let object_path = resolve_bazel_path("NETPROBE_TEST_EBPF_OBJECT");
        let elf = fs::read(&object_path)
            .unwrap_or_else(|e| panic!("failed to read {}: {e}", object_path.display()));
        let maps = parse_elf_maps(&elf);

        assert!(
            maps.contains_key(FLOW_TABLE_MAP),
            "missing map {FLOW_TABLE_MAP} in {} (found: {:?})",
            object_path.display(),
            maps.keys().collect::<Vec<_>>()
        );
        let flow_to_pid_max = maps.get(FLOW_TO_PID_MAP).unwrap_or_else(|| {
            panic!("missing map {FLOW_TO_PID_MAP} in {}", object_path.display())
        });
        let socket_to_pid_max = maps.get(SOCKET_TO_PID_MAP).unwrap_or_else(|| {
            panic!(
                "missing map {SOCKET_TO_PID_MAP} in {}",
                object_path.display()
            )
        });

        assert_eq!(
            *flow_to_pid_max,
            Some(MAX_FLOW_TO_PID_MAX_ENTRIES),
            "{FLOW_TO_PID_MAP} compile-time ceiling in ELF must match MAX_FLOW_TO_PID_MAX_ENTRIES"
        );
        assert_eq!(
            *socket_to_pid_max,
            Some(MAX_SOCKET_TO_PID_MAX_ENTRIES),
            "{SOCKET_TO_PID_MAP} compile-time ceiling in ELF must match MAX_SOCKET_TO_PID_MAX_ENTRIES"
        );
    }

    fn run_netprobe_with_config_until_ipc_ready(
        bin: &Path,
        config_json: &str,
        extra_args: &[&str],
        extra_envs: &[(&str, &str)],
    ) -> String {
        let dir = tempfile::Builder::new()
            .prefix("np")
            .tempdir_in("/tmp")
            .expect("create short /tmp dir for Unix socket");
        let socket_path = dir.path().join("i.sock");
        assert!(
            socket_path.as_os_str().len() < 108,
            "Unix socket path {} exceeds 108 bytes",
            socket_path.display()
        );

        let config_path = dir.path().join("config.json");
        fs::write(&config_path, config_json).expect("write netprobe test config");

        let log_path = dir.path().join("netprobe.log");
        let stdout_file = File::create(&log_path).expect("create netprobe log");
        let stderr_file = stdout_file.try_clone().expect("clone log handle");

        let mut cmd = Command::new(bin);
        cmd.arg("--socket")
            .arg(&socket_path)
            .arg("--config")
            .arg(&config_path)
            .args(["--health-port", "0", "--skip-cap-check", "--allow-root"])
            .args(extra_args)
            .stdout(Stdio::from(stdout_file))
            .stderr(Stdio::from(stderr_file));

        cmd.env_remove(FLOW_TO_PID_ENV)
            .env_remove(SOCKET_TO_PID_ENV);
        for (key, value) in extra_envs {
            cmd.env(key, value);
        }

        let mut child = cmd
            .spawn()
            .unwrap_or_else(|e| panic!("failed to spawn {}: {e}", bin.display()));

        let start_deadline = Instant::now() + Duration::from_secs(15);
        let mut connected = false;
        while Instant::now() < start_deadline {
            if let Some(status) = child.try_wait().expect("poll child status") {
                let logs = fs::read_to_string(&log_path).unwrap_or_default();
                panic!(
                    "netprobe exited prematurely with {status} (args={extra_args:?}, envs={extra_envs:?}):\n{logs}"
                );
            }
            if let Ok(stream) = UnixStream::connect(&socket_path) {
                drop(stream);
                connected = true;
                break;
            }
            thread::sleep(Duration::from_millis(25));
        }

        if !connected {
            let _ = child.kill();
            let _ = child.wait();
            let logs = fs::read_to_string(&log_path).unwrap_or_default();
            panic!(
                "timed out waiting for netprobe IPC socket {} (args={extra_args:?}, envs={extra_envs:?}):\n{logs}",
                socket_path.display()
            );
        }

        let pid = Pid::from_raw(i32::try_from(child.id()).expect("pid fits i32"));
        kill(pid, Signal::SIGTERM).expect("send SIGTERM to netprobe");

        let stop_deadline = Instant::now() + Duration::from_secs(10);
        let status = loop {
            if let Some(status) = child.try_wait().expect("wait for netprobe shutdown") {
                break status;
            }
            if Instant::now() >= stop_deadline {
                let _ = child.kill();
                let _ = child.wait();
                let logs = fs::read_to_string(&log_path).unwrap_or_default();
                panic!("netprobe did not exit within 10s after SIGTERM:\n{logs}");
            }
            thread::sleep(Duration::from_millis(25));
        };

        let logs = fs::read_to_string(&log_path).unwrap_or_default();
        assert!(
            status.success(),
            "netprobe failed on SIGTERM shutdown with {status} (args={extra_args:?}, envs={extra_envs:?}):\n{logs}"
        );
        logs
    }

    fn run_netprobe_until_ipc_ready(
        bin: &Path,
        extra_args: &[&str],
        extra_envs: &[(&str, &str)],
    ) -> String {
        run_netprobe_with_config_until_ipc_ready(
            bin,
            r#"{"enabled":false,"capture_interfaces":[],"flow_to_pid_max_entries":90000,"socket_to_pid_max_entries":90000}"#,
            extra_args,
            extra_envs,
        )
    }

    /// Builds a minimal valid little-endian ELF64 BPF relocatable object with zero maps.
    fn minimal_empty_bpf_elf() -> Vec<u8> {
        let shstrtab = b"\0.shstrtab\0";
        let shstrtab_offset: u64 = 64;
        let shoff: u64 = 80; // 8-byte aligned after 64-byte header + 11-byte .shstrtab
        let mut elf = vec![0u8; (shoff as usize) + 2 * 64];

        // ELF64 header
        elf[0..4].copy_from_slice(b"\x7fELF");
        elf[4] = 2; // ELFCLASS64
        elf[5] = 1; // ELFDATA2LSB
        elf[6] = 1; // EV_CURRENT
        elf[0x10..0x12].copy_from_slice(&1u16.to_le_bytes()); // ET_REL
        elf[0x12..0x14].copy_from_slice(&247u16.to_le_bytes()); // EM_BPF
        elf[0x14..0x18].copy_from_slice(&1u32.to_le_bytes()); // EV_CURRENT
        elf[0x28..0x30].copy_from_slice(&shoff.to_le_bytes()); // e_shoff
        elf[0x34..0x36].copy_from_slice(&64u16.to_le_bytes()); // e_ehsize
        elf[0x3a..0x3c].copy_from_slice(&64u16.to_le_bytes()); // e_shentsize
        elf[0x3c..0x3e].copy_from_slice(&2u16.to_le_bytes()); // e_shnum
        elf[0x3e..0x40].copy_from_slice(&1u16.to_le_bytes()); // e_shstrndx

        // .shstrtab section contents
        elf[shstrtab_offset as usize..shstrtab_offset as usize + shstrtab.len()]
            .copy_from_slice(shstrtab);

        // Section header 1 (.shstrtab); section header 0 remains all zeros (SHT_NULL)
        let sh1 = (shoff as usize) + 64;
        elf[sh1..sh1 + 4].copy_from_slice(&1u32.to_le_bytes()); // sh_name
        elf[sh1 + 4..sh1 + 8].copy_from_slice(&SHT_STRTAB.to_le_bytes()); // sh_type
        elf[sh1 + 24..sh1 + 32].copy_from_slice(&shstrtab_offset.to_le_bytes()); // sh_offset
        elf[sh1 + 32..sh1 + 40].copy_from_slice(&(shstrtab.len() as u64).to_le_bytes()); // sh_size
        elf[sh1 + 48..sh1 + 56].copy_from_slice(&1u64.to_le_bytes()); // sh_addralign

        elf
    }

    #[test]
    #[ignore = "needs the built netprobe binary; run //rust/netprobe:ebpf_map_sizing_test"]
    fn shipped_binary_accepts_pid_map_cli_flags_and_env_vars() {
        const FLOW_CLAMP: &str =
            "configured flow_to_pid max_entries=2097152 exceeds object ceiling 1048576; clamping to 1048576";
        const SOCKET_CLAMP: &str =
            "configured socket_to_pid max_entries=2097152 exceeds object ceiling 1048576; clamping to 1048576";

        struct CliEnvCase {
            label: &'static str,
            args: &'static [&'static str],
            envs: &'static [(&'static str, &'static str)],
            expected: &'static [&'static str],
            forbidden: &'static [&'static str],
        }

        let bin = resolve_bazel_path("NETPROBE_BINARY");

        let cases = [
            CliEnvCase {
                label: "in-range cli flags",
                args: &[
                    "--flow-to-pid-max-entries",
                    "32768",
                    "--socket-to-pid-max-entries",
                    "16384",
                ],
                envs: &[],
                expected: &[],
                forbidden: &["exceeds object ceiling"],
            },
            CliEnvCase {
                label: "cli zero overrides",
                args: &[
                    "--flow-to-pid-max-entries",
                    "0",
                    "--socket-to-pid-max-entries",
                    "0",
                ],
                envs: &[],
                expected: &[],
                forbidden: &["exceeds object ceiling"],
            },
            CliEnvCase {
                label: "over-ceiling flow_to_pid cli flag",
                args: &["--flow-to-pid-max-entries", "2097152"],
                envs: &[],
                expected: &[FLOW_CLAMP],
                forbidden: &[SOCKET_CLAMP],
            },
            CliEnvCase {
                label: "over-ceiling socket_to_pid cli flag",
                args: &["--socket-to-pid-max-entries", "2097152"],
                envs: &[],
                expected: &[SOCKET_CLAMP],
                forbidden: &[FLOW_CLAMP],
            },
            CliEnvCase {
                label: "over-ceiling flow_to_pid env var",
                args: &[],
                envs: &[(FLOW_TO_PID_ENV, "2097152")],
                expected: &[FLOW_CLAMP],
                forbidden: &[SOCKET_CLAMP],
            },
            CliEnvCase {
                label: "over-ceiling socket_to_pid env var",
                args: &[],
                envs: &[(SOCKET_TO_PID_ENV, "2097152")],
                expected: &[SOCKET_CLAMP],
                forbidden: &[FLOW_CLAMP],
            },
            CliEnvCase {
                label: "cli flag takes precedence over env var",
                args: &["--flow-to-pid-max-entries", "32768"],
                envs: &[(FLOW_TO_PID_ENV, "2097152")],
                expected: &[],
                forbidden: &[FLOW_CLAMP],
            },
        ];

        for CliEnvCase {
            label,
            args,
            envs,
            expected,
            forbidden,
        } in cases
        {
            let logs = run_netprobe_until_ipc_ready(&bin, args, envs);
            for needle in expected {
                assert_eq!(
                    logs.matches(needle).count(),
                    1,
                    "{label}: expected warning {needle:?} exactly once in logs:\n{logs}"
                );
            }
            for needle in forbidden {
                assert!(
                    !logs.contains(needle),
                    "{label}: unexpected {needle:?} in logs:\n{logs}"
                );
            }
        }

        let invalid_flag = Command::new(&bin)
            .args([
                "--socket",
                "/tmp/np-invalid.sock",
                "--flow-to-pid-max-entries",
                "not-a-number",
            ])
            .env_remove(FLOW_TO_PID_ENV)
            .env_remove(SOCKET_TO_PID_ENV)
            .output()
            .expect("run netprobe with invalid flag");
        assert!(
            !invalid_flag.status.success(),
            "non-numeric --flow-to-pid-max-entries must be rejected"
        );

        for env_name in [FLOW_TO_PID_ENV, SOCKET_TO_PID_ENV] {
            let invalid_env = Command::new(&bin)
                .args(["--socket", "/tmp/np-invalid.sock"])
                .env_remove(FLOW_TO_PID_ENV)
                .env_remove(SOCKET_TO_PID_ENV)
                .env(env_name, "not-a-number")
                .output()
                .expect("run netprobe with invalid env var");
            let stderr = String::from_utf8_lossy(&invalid_env.stderr);
            assert!(
                !invalid_env.status.success(),
                "non-numeric {env_name} must be rejected"
            );
            assert!(
                stderr.contains("not-a-number"),
                "{env_name} rejection must cite the invalid value:\n{stderr}"
            );
        }
    }

    #[test]
    #[ignore = "needs the built netprobe binary; run //rust/netprobe:ebpf_map_sizing_test"]
    fn shipped_binary_honors_json_config_version_and_help_contract() {
        let bin = resolve_bazel_path("NETPROBE_BINARY");

        let version_out = Command::new(&bin)
            .arg("--version")
            .output()
            .expect("run netprobe --version");
        assert!(
            version_out.status.success(),
            "netprobe --version failed: {}",
            String::from_utf8_lossy(&version_out.stderr)
        );
        let version_stdout = String::from_utf8_lossy(&version_out.stdout);
        assert!(
            version_stdout.contains("0.2.83"),
            "expected netprobe --version to report 0.2.83, got: {version_stdout:?}"
        );

        let help_out = Command::new(&bin)
            .arg("--help")
            .output()
            .expect("run netprobe --help");
        assert!(
            help_out.status.success(),
            "netprobe --help failed: {}",
            String::from_utf8_lossy(&help_out.stderr)
        );
        let help_stdout = String::from_utf8_lossy(&help_out.stdout);
        for expected in [
            "--flow-to-pid-max-entries",
            FLOW_TO_PID_ENV,
            "--socket-to-pid-max-entries",
            SOCKET_TO_PID_ENV,
        ] {
            assert!(
                help_stdout.contains(expected),
                "expected netprobe --help to document {expected}, got:\n{help_stdout}"
            );
        }

        let legacy_logs = run_netprobe_with_config_until_ipc_ready(
            &bin,
            r#"{"enabled":false,"capture_interfaces":[]}"#,
            &[],
            &[],
        );
        assert!(
            !legacy_logs.contains("exceeds object ceiling"),
            "legacy JSON without pid map fields must not warn:\n{legacy_logs}"
        );

        let over_ceiling_json = r#"{"enabled":false,"capture_interfaces":[],"flow_to_pid_max_entries":2097152,"socket_to_pid_max_entries":3000000}"#;
        let flow_warn = "configured flow_to_pid max_entries=2097152 exceeds object ceiling 1048576; clamping to 1048576";
        let socket_warn = "configured socket_to_pid max_entries=3000000 exceeds object ceiling 1048576; clamping to 1048576";

        let json_clamp_logs =
            run_netprobe_with_config_until_ipc_ready(&bin, over_ceiling_json, &[], &[]);
        assert_eq!(
            json_clamp_logs.matches(flow_warn).count(),
            1,
            "over-ceiling JSON flow_to_pid must warn once:\n{json_clamp_logs}"
        );
        assert_eq!(
            json_clamp_logs.matches(socket_warn).count(),
            1,
            "over-ceiling JSON socket_to_pid must warn once:\n{json_clamp_logs}"
        );

        let override_logs = run_netprobe_with_config_until_ipc_ready(
            &bin,
            over_ceiling_json,
            &["--flow-to-pid-max-entries", "32768"],
            &[],
        );
        assert!(
            !override_logs.contains(flow_warn),
            "CLI flag must override over-ceiling JSON flow_to_pid:\n{override_logs}"
        );
        assert_eq!(
            override_logs.matches(socket_warn).count(),
            1,
            "unoverridden over-ceiling JSON socket_to_pid must still warn once:\n{override_logs}"
        );
    }

    #[test]
    #[ignore = "needs the built netprobe binary; run //rust/netprobe:ebpf_map_sizing_test"]
    fn missing_map_ebpf_object_fails_closed_and_enabled_startup_warns_once() {
        let dir = tempfile::Builder::new()
            .prefix("np")
            .tempdir_in("/tmp")
            .expect("create short /tmp dir");
        let empty_elf_path = dir.path().join("empty_bpf.o");
        fs::write(&empty_elf_path, minimal_empty_bpf_elf()).expect("write minimal BPF ELF");

        let direct_err = load_netprobe_ebpf(&empty_elf_path, &Config::default())
            .expect_err("eBPF object without expected maps must fail closed");
        let direct_msg = format!("{direct_err:#}");
        assert!(
            direct_msg.contains("is missing expected map flow_table (configured max_entries=65536)"),
            "expected missing-map fail-closed error from load_netprobe_ebpf, got: {direct_msg}"
        );

        let bin = resolve_bazel_path("NETPROBE_BINARY");
        let socket_path = dir.path().join("i.sock");
        let config_path = dir.path().join("enabled.json");
        fs::write(&config_path, r#"{"enabled":true,"capture_interfaces":[]}"#)
            .expect("write enabled netprobe config");

        let output = Command::new(&bin)
            .arg("--socket")
            .arg(&socket_path)
            .arg("--config")
            .arg(&config_path)
            .arg("--ebpf-object")
            .arg(&empty_elf_path)
            .args([
                "--health-port",
                "0",
                "--skip-cap-check",
                "--allow-root",
                "--flow-to-pid-max-entries",
                "2097152",
                "--socket-to-pid-max-entries",
                "2097152",
            ])
            .env_remove(FLOW_TO_PID_ENV)
            .env_remove(SOCKET_TO_PID_ENV)
            .output()
            .expect("run enabled netprobe with mapless eBPF object");

        let combined = format!(
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            !output.status.success(),
            "enabled netprobe with missing maps must fail closed:\n{combined}"
        );
        assert!(
            combined.contains("is missing expected map flow_table (configured max_entries=65536)"),
            "enabled netprobe must report missing expected map:\n{combined}"
        );
        assert_eq!(
            combined
                .matches("configured flow_to_pid max_entries=2097152 exceeds object ceiling 1048576; clamping to 1048576")
                .count(),
            1,
            "enabled=true startup must emit flow_to_pid clamp warning exactly once:\n{combined}"
        );
        assert_eq!(
            combined
                .matches("configured socket_to_pid max_entries=2097152 exceeds object ceiling 1048576; clamping to 1048576")
                .count(),
            1,
            "enabled=true startup must emit socket_to_pid clamp warning exactly once:\n{combined}"
        );
    }
}

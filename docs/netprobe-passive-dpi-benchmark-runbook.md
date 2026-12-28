# Netprobe Passive DPI Asset Classification Benchmark and Validation Runbook

Operational runbook for validating `serviceradar-netprobe` passive DPI asset
classification (issue #7954): Criterion microbenchmark baseline, single-NIC
Linux host overhead procedure, concurrency audit notes, and offline clean-room
public ICS/SCADA PCAP validation summary.

This document is ASCII-only and lives under `docs/` root (not the published
Docusaurus site under `docs/docs/`). All recorded fixtures and validation
summaries are aggregate or class-level only; no captured IPs, MAC addresses,
hostnames, serials, or payloads are stored in this repository.

## 1. Criterion Microbenchmark Baseline

Target: `//rust/netprobe:dpi_classifier_bench` (`rust/netprobe/benches/dpi_classifier_bench.rs`).

Command:

```sh
cargo bench -p serviceradar-netprobe --bench dpi_classifier_bench --offline -- --noplot
```

Baseline results (release profile, 20 samples, 100 ms warm-up, 300 ms
measurement window, macOS arm64 host, all-synthetic RFC 5737 / RFC 7042
fixtures):

| Group | Benchmark | Median | Range |
| --- | --- | --- | --- |
| `ot_dissectors` | `cea852_lonworks_data` | 1.62 ns | 1.59 - 1.65 ns |
| `ot_dissectors` | `iec104_i_frame` | 1.74 ns | 1.74 - 1.75 ns |
| `ot_dissectors` | `cip_implicit_io` | 2.70 ns | 2.66 - 2.75 ns |
| `ot_dissectors` | `dnp3_frame` | 4.99 ns | 4.76 - 5.17 ns |
| `ot_dissectors` | `bacnet_i_am` | 6.02 ns | 5.93 - 6.14 ns |
| `ot_dissectors` | `profinet_dcp_eth` | 62.12 ns | 61.50 - 62.83 ns |
| `ot_dissectors` | `ethernet_ip_list_identity` | 105.02 ns | 104.01 - 106.55 ns |
| `ot_dissectors` | `modbus_tcp_mei` | 130.62 ns | 129.61 - 131.92 ns |
| `ot_dissectors` | `s7comm_szl` | 277.60 ns | 275.78 - 280.12 ns |
| `ot_dissectors` | `opc_ua_get_endpoints` | 448.18 ns | 446.44 - 451.19 ns |
| `dpi_pipeline` | `observe_profinet_dcp_packet` | 102.96 ns | 102.33 - 103.62 ns |
| `dpi_pipeline` | `observe_ot_modbus_packet` | 686.59 ns | 675.71 - 696.46 ns |
| `dpi_pipeline` | `phase2_http1` | 748.78 ns | 730.53 - 763.30 ns |
| `dpi_pipeline` | `observe_dhcpv4_discover` | 783.14 ns | 776.76 - 793.54 ns |
| `dpi_pipeline` | `observe_ssdp_notify` | 977.21 ns | 970.02 - 985.06 ns |
| `classifier` | `classify_multi_family_fusion` | 531.11 ns | 524.64 - 536.62 ns |
| `classifier` | `observe_single_ot_signal` | 977.51 ns | 970.62 - 984.88 ns |

## 2. Concurrency Audit (Loom)

Checked `Cargo.toml`, `rust/netprobe/src/classifier.rs`,
`rust/netprobe/src/packet_tap.rs`, and `rust/netprobe/src/af_xdp_classifier.rs`:

- `loom` is not a workspace dependency.
- `ClassifierEngine` is single-threaded and holds only an immutable
  `Arc<RulePack>`.
- `PacketTapConsumers` and `AfXdpClassifierRuntime` coordinate shutdown and
  buffering with `Arc<AtomicBool>` stop flags and `crossbeam_channel::bounded`
  channels rather than custom lock-free data structures.
- No custom atomic state machine requires a Loom model test; adding `loom` to
  the workspace is intentionally deferred unless custom lock-free primitives are
  introduced.

## 3. Offline Clean-Room Public ICS/SCADA PCAP Validation (Task 2.3)

All third-party public captures were downloaded exclusively into an out-of-tree
scratch directory (`/Volumes/Build/scratch/ics-pcaps-7954/`), replayed offline
through `serviceradar-netprobe replay --pcap <file> --format json` with all nine
OT dissectors enabled, and deleted immediately after recording the aggregate
results below. Zero third-party PCAP bytes or real identifiers were committed.

Corpora tested (155 captures total):

- CISA/INL `icsnpp-*` test traces (`bacnet`, `dnp3`, `enip`, `modbus`,
  `opcua-binary`, `profinet-io-cm`, `s7comm`): 60 files
- Public `ICS-pcap` repository (pulled non-4SICS protocol traces): 55 files
- Wireshark OT coverage captures (including `lon_coverage.pcap`,
  `profinet_coverage.pcapng`, `s7comm_szl_ids_coverage.pcap`,
  `mbtcp_coverage.pcapng`, `opcua_coverage.pcap`, `bacnet_coverage.pcap`,
  `dnp_coverage.pcap`, `cip_coverage.pcap`, `enip_coverage.pcap`): 40 files

Aggregate results after fixes:

| Corpus | Files | Errors / Crashes | Packets Read / Parsed / Skipped | Hosts | OT Hosts | OT Classified | Firmware / Model | DNS False Positives |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `icsnpp-*` | 60 | 0 / 0 | 28,855 / 28,855 / 0 | 123 | 113 | 107 | 35 / 32 | 0 |
| `ICS-pcap` | 55 | 0 / 0 | 25,125 / 23,289 / 1,836 | 104 | 100 | 94 | 3 / 3 | 0 |
| Wireshark OT | 40 | 0 / 0 | 12,306 / 12,255 / 51 | 74 | 73 | 65 | 2 / 4 | 0 |
| **Total** | **155** | **0 / 0** | **66,286 / 64,399 / 1,887** | **301** | **286** | **266** | **40 / 39** | **0** |

Notes on skipped packets and remaining unclassified OT hosts:

- 1,836 of the 1,887 skipped packets are RS-485 serial BACnet MS/TP captures
  (non-Ethernet/IP link type).
- The 20 unclassified OT hosts come from mid-stream or role-ambiguous frames
  (`OtRole::Unknown`, such as `SendUnitData`, `TESTFR`, or OPC UA
  `OPN`/`MSG`/`CLO` without `HEL`/`ACK`/`ERR`).
- All 9 Phase 2 OT dissectors detected real wire traffic: `bacnet_ip`,
  `cea852_lonworks`, `dnp3`, `ethernet_ip_cip`, `iec104`, `modbus_tcp`,
  `opc_ua`, `profinet_dcp`, and `s7comm`.

Defects discovered and fixed with 100% synthetic regression tests:

1. `rust/netprobe/src/dpi/ot/s7comm.rs`: multi-record SZL `0x0011` parsing
   overwrote a previously matched `family` when a later auxiliary record (for
   example index `0x0081`) did not carry a family token. Partial-list SZL IDs
   (`0x0111`, `0x011C`) were also rejected by an exact match on `0x0011`/`0x001C`.
2. `rust/netprobe/src/dpi/ot/bacnet_ip.rs`: `ReadPropertyMultiple` (`0x0E`)
   Confirmed-Request and Complex-ACK (including segmented `0x38` APDUs) were not
   recognized.
3. `rust/netprobe/src/dpi.rs`: `classify_dns_message` matched arbitrary 12-byte
   UDP/TCP payloads on non-53 ports with 0.70 confidence, causing widespread
   false `dns` tags across OT captures. It now requires port 53.
4. `rust/netprobe/data/asset_classification_rules.json` (and synced copy under
   `elixir/serviceradar_core/priv/device_enrichment/`): added lower-priority
   role-based fallback rules (`ot-s7-server-plc`, `ot-s7-client-scada`,
   `ot-enip-server-plc`, `ot-enip-client-scada`) so hosts observed without SZL
   or `ListIdentity` in the capture window still classify cleanly.

## 4. Single-NIC Linux Host Overhead Benchmark Procedure (Tasks 0.4 / 4.3)

Use `scripts/bench-netprobe-host-overhead.sh` on a dedicated Linux host with
TC/eBPF support (`iperf3`, `curl`, `python3`, and optionally `wrk` installed):

```sh
scripts/bench-netprobe-host-overhead.sh \
  --iface eth0 \
  --iperf-server 192.0.2.20 \
  --http-url http://192.0.2.20:8080/health \
  --netprobe-metrics http://127.0.0.1:9090/metrics \
  --duration 30 \
  --output /tmp/netprobe-host-bench.json
```

The script supports `--phase baseline|active|both` and emits JSON containing:

- `iperf3_gbps`, `iperf3_retransmits`, and `deltas.throughput_pct`
- `http_p99_ms` and `deltas.http_p99_pct`
- `netprobe_cpu_pct` and `netprobe_rss_kib` (from `/proc/<pid>/stat` and
  `/proc/<pid>/status`)
- `drop_counter_deltas` (difference across the run for Prometheus counters
  matching `drop|overflow|lost`)

Gate expectations before enabling new dissectors by default:

- Zero sustained perf-ring / kernel drop counter growth during the test window.
- `iperf3` throughput delta and HTTP p99 latency delta within the deployment
  budget (no regression from `TC_ACT_OK` pass-through posture).
- `netprobe` CPU% and RSS bounded within the Visibility Profile budget.

## 5. Rollout and Rollback

- Keep all Phase 2 OT dissectors off by default and enable per profile in
  Visibility Profiles (`profinet_dcp` additionally requires the explicit
  `profinet_dcp_interfaces` allowlist).
- Keep `allow_passive_host_creation` and all `dpi.capture.*` opt-in flags set
  to `false` by default.
- Rollback disables the affected dissector flags or reverts the Visibility
  Profile to its previous revision; no database migration rollback is required
  because passive classification fields are additive.

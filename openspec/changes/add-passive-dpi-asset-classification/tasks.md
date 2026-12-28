## 0. Prerequisite Alignment and Host Overhead Benchmark Gate

- [x] 0.1 Confirm #3884 (`netprobe_tc_packet_tap` -> `PacketTapConsumers` -> `AfXdpClassifierRuntime`) interface contract, `TC_ACT_OK` posture, `TAP_SNAPLEN <= 2048` B, atomic per-flow `redirect_budget <= 16`, and fixed `128 KiB/CPU` non-blocking perf ring with per-CPU drop counter (verified in `rust/netprobe/ebpf/src/lib.rs` and `rust/netprobe/src/packet_tap.rs`)
- [ ] 0.2 Verify bounded per-CPU round-robin poll fairness and clean shutdown drain behavior under synthetic ring flood (requires live Linux host perf-ring flood run)
- [x] 0.3 Extend `rust/netprobe/benches/` with a passive asset-classification microbenchmark covering CPU share, RSS, allocations per packet, and dissector latency across mixed IT/IoT/OT frames (`rust/netprobe/benches/dpi_classifier_bench.rs`; baseline recorded in `docs/netprobe-passive-dpi-benchmark-runbook.md`)
- [x] 0.4 Add a reproducible single-NIC Linux host overhead benchmark script/runbook (baseline vs TC tap + Phase 1 dissectors) measuring `iperf3` throughput delta, HTTP p99 latency delta, CPU%, RSS, and kernel/ring drop counters (`scripts/bench-netprobe-host-overhead.sh`, `docs/netprobe-passive-dpi-benchmark-runbook.md`)
- [ ] 0.5 Record passing Phase 0 baseline results before enabling any new dissector by default (Criterion microbench baseline recorded; live single-NIC Linux host overhead run pending physical Linux host)

## 1. Phase 1 -- High-Signal IT and IoT Passive Dissectors and Classifier

- [ ] 1.1 Add additive protobuf messages (`AssetClassificationBatch`, `AssetClassificationObservation`, `ClassificationEvidence`) and runtime config budget fields (`max_events_per_sec`, `cpu_budget_pct`, `allow_passive_host_creation`, `dpi.capture.*`) in `proto/agent/netprobe/v1/netprobe.proto`; verify `make proto-breaking` and keep `DpiEvent` unchanged (shipped as JSON envelope `serviceradar.netprobe.asset_classification.v1` via `AddonService` + `addons/netprobe/config.schema.json`; proto fields not added)
- [x] 1.2 Define the versioned JSON classification rule-pack schema (no OUI table; OUI stays in core `MacVendor`; `schema_version`, `pack_version`, detached SHA-256 digest over the exact pack file bytes, bounded match operators, independent evidence families, disagreement cap) and report pack digest in `PingAck` (`classification_rule_pack.version` / `classification_rule_pack.sha256` in `addon_service.rs`)
- [x] 1.3 Extend `rust/netprobe/src/dpi/dhcp.rs` with extraction of DHCPv4/v6 `chaddr`, DUID type/enterprise number, option presence/order, and Options 55/ORO; parse Options 60/16 Vendor Class, 12/39 Hostname/FQDN, and 61 Client ID only when the matching `dpi.capture.*` flag is enabled (default `false`), otherwise skip them without copying or caching
- [ ] 1.4 Implement bounded, zero-panic, payload-validated Phase 1 dissectors in `rust/netprobe/src/dpi/` (independent module toggles):
  - [x] 1.4.1 DHCPv4/v6 (`dhcpv4_asset`, `dhcpv6_asset`)
  - [x] 1.4.2 SSDP/UPnP (`ssdp_upnp`)
  - [x] 1.4.3 NetBIOS/NBNS (`nbns_role`) and LLMNR (`llmnr_header`) reusing `mdns.rs` jump guards
  - [x] 1.4.4 IPP/JetDirect (`ipp_jetdirect`)
  - [x] 1.4.5 RTSP/ONVIF WS-Discovery (`rtsp_onvif`)
  - [x] 1.4.6 SIP/SDP (`sip_sdp`) reusing `fingerprint.rs` banner parsing + Recog/Satori
  - [ ] 1.4.7 Passive SNMP `sysDescr`/`sysObjectID` (`snmp_passive`) with non-recursive bounded BER TLV parsing (community string never retained or emitted)
- [x] 1.5 Implement the bounded LRU host-signal cache and multi-signal classifier in `rust/netprobe/src/classifier/` fusing DHCP, SSDP, NBNS, LLMNR, IPP/JetDirect, RTSP/ONVIF, SIP/SDP, passive SNMP, mDNS, p0f, JA4/JA4S, HASSH, Recog, Satori, and observed L7 protocols (OUI delegated to core `MacVendor`) with disagreement and ambiguity handling
- [x] 1.6 Wire Phase 1 protocol toggles, `max_events_per_sec`, `cpu_budget_pct`, and `dpi.capture.*` flags through `runtime_config.rs`, `addons/netprobe/config.schema.json`, `VisibilityProfile`, `VisibilityCompiler`, and `visibility_profiles_live/`
- [x] 1.7 Add synthetic unit tests (positive, port-only false-positive rejection, full truncated-prefix sweeps `0..len`, privacy-redaction checks), fuzz targets, stack-frame bounds, and allocation tests for every Phase 1 dissector
- [x] 1.8 Build the `AssetClassificationBatch` encoder with per-host coalescing/refresh bounds, kept unwired from `AddonService` (Phase 1/2 classify into the local host-signal cache only) until task 3.1 registers the core decoder

## 2. Phase 2 -- Clean-Room OT / ICS / BMS Passive Dissectors

- [x] 2.1 Implement bounded, zero-panic, clean-room OT dissectors (all opt-in / off by default):
  - [x] 2.1.1 Modbus TCP (`modbus_tcp`, `tcp/502`, FC profile + FC 43/MEI 14 Device Identification)
  - [x] 2.1.2 EtherNet/IP & CIP (`ethernet_ip_cip`, `tcp/44818`, `udp/44818,2222`, `ListIdentity` & `GetAttributeSingle`)
  - [x] 2.1.3 BACnet/IP (`bacnet_ip`, `udp/47808`, `Who-Is` / `I-Am` / `ReadProperty` / `ReadPropertyMultiple`)
  - [x] 2.1.4 Siemens S7comm/S7comm+ (`s7comm`, `tcp/102`, TPKT/COTP + SZL `0x0011`/`0x0111`/`0x001C`/`0x011C`)
  - [x] 2.1.5 OPC UA (`opc_ua`, `tcp/4840`, `GetEndpoints` / `ApplicationDescription`)
  - [x] 2.1.6 DNP3 (`dnp3`, `tcp/udp 20000`, CRC-16 header check + master/outstation role)
  - [x] 2.1.7 IEC 60870-5-104 (`iec104`, `tcp/2404`, frame/ASDU profile + role)
  - [x] 2.1.8 PROFINET DCP (`profinet_dcp`, L2 `0x8892` gated by per-interface eBPF allowlist flag)
  - [x] 2.1.9 CEA-852 / LonWorks (`cea852_lonworks`, `udp/1628,1629`, #3452)
- [x] 2.2 Extend the classification rule pack with open-spec OT vendor/device-type/Purdue mappings (Modbus/CIP/BACnet/S7/OPC UA/DNP3/IEC-104/PROFINET/LonWorks)
- [x] 2.3 Run the offline clean-room public-PCAP validation harness against Netresec, Wireshark SampleCaptures, CISA/INL, and S4x corpora; confirm zero third-party PCAP bytes or real identifiers are committed (155 public captures validated offline across CISA/INL `icsnpp-*`, `ICS-pcap`, and Wireshark OT coverage; aggregate counts recorded in `docs/netprobe-passive-dpi-benchmark-runbook.md` and scratch PCAPs deleted)
- [x] 2.4 Add synthetic unit tests, truncated-prefix sweeps, fuzz targets, and privacy/role-classification tests for every Phase 2 dissector (`rust/netprobe/tests/dpi_classifier_props.rs` + unit tests in `rust/netprobe/src/dpi/ot/*.rs`)

## 3. Phase 3 -- Passive Host Discovery, DIRE-Safe Promotion, API/SRQL, and UI/Atlas

- [ ] 3.1 Add `ServiceRadar.Inventory.Discovery.Decoders.AssetClassification` and register `serviceradar.netprobe.asset_classification.v1` in `DiscoverySchemaRegistry` (`:enrichment_only` default, `SourcePolicy.observer_agent_source?` enforced, consistency tests in `discovery_schema_registry_test.exs`), then wire `netprobe` emission of `serviceradar.netprobe.asset_classification.v1` envelopes over `AddonService` in the same release (confirm zero Go changes needed in `go/pkg/agent/netprobe/addon_pump.go`) (decoder, registry entry, and `AddonService` stream shipped; live `asset_classification_tx.send(...)` producer in `netprobe` not yet wired)
- [ ] 3.2 Update `SourcePolicy` and optional companion presence emission for `allow_passive_host_creation` (default `false`): emit only for L2 broadcast/multicast frames that pass on-segment `SegmentScope` and carry an anchorable non-randomized source MAC, with `Address.rank(ip) > 0` for any bound IP (no alias-IP substitute); keep unicast OT responses such as Modbus FC 43/14 enrichment-only; never match/merge by hostname; never mint from arbitrary routed 5-tuples (`allow_passive_host_creation` config/compiler flag shipped; companion presence emission not yet implemented)
- [x] 3.3 Apply passive vendor writes (first possible once 3.1 enables emission) at `oui` (`strength: 2`) plus structured `metadata.passive_classification`; defer any `AttributeStrength` / `sr_attribute_write_accepted/4` vendor ladder migration to a follow-up change, only if passive DPI must outrank IEEE OUI
- [x] 3.4 Extend `DeviceEnrichmentRules` and `Enrichment.merge_classification_metadata/2` to load the shared versioned JSON rule pack (verifying its detached SHA-256 digest over the exact file bytes) alongside the existing YAML enrichment rules, fuse passive DPI with IEEE OUI (`MacVendor`) and SNMP/mDNS/Recog, and persist bounded `device_class`, `purdue_level`, `firmware_version`, `observed_protocols`, `classification_confidence`, `classification_pack_version`, and `classification_evidence`
- [x] 3.5 Add shared domain query/override APIs and RBAC-protected HTTP/JSON endpoints (`devices:read` / `devices:write`); register any mobile/CLI routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive/negative scope tests
- [x] 3.6 Update `rust/srql/src/models/inventory.rs` (`DeviceRow`), `rust/srql/src/query/devices.rs`, and supporting DB indexes so `in:devices` projects and filters `device_class`, `purdue_level`, `vendor_name`, `model`, `firmware_version`, `observed_protocols`, `classification_confidence`, `classification_pack_version`, and `classification_evidence`
- [x] 3.7 Update Inventory UI, Device Details Network Visibility card (`visibility_components.ex`), and Visibility Profiles settings (`visibility_profiles_live/`) to surface device class, Purdue level, firmware, observed protocols, evidence breakdown, disagreement indicators, and profile resource controls
- [x] 3.8 Update Atlas (`bitmap_source.ex` and `god_view_nif/src/bitmap_index.rs`) with an additive semantic `asset_class` facet and node badges/filters while preserving numeric `device_class` (`type_id`) compatibility

## 4. Verification and Rollout Gate

- [x] 4.1 Run synthetic identity-safety DB tests proving zero hostname merges, collector `agent_id` isolation, randomized-MAC non-anchoring, authoritative-source precedence over passive DPI, and opt-in host-creation gating (`elixir/serviceradar_core/test/serviceradar/inventory/asset_classification_test.exs`)
- [ ] 4.2 Run remote Bazel quality/test checks across `//rust/netprobe/...`, `//rust/srql/...`, `//elixir/serviceradar_core/...`, `//elixir/web-ng/...`, and `make proto-breaking` (`//rust/netprobe/...` 12/12 passed on RBE; remaining full cross-stack gate runs with PR CI)
- [ ] 4.3 Verify single-NIC Linux host overhead gate passes with Phase 1 enabled and document rollout/rollback procedure and Visibility Profile defaults (rollout/rollback procedure and benchmark script documented; live single-NIC Linux host overhead run pending physical Linux host)

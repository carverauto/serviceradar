# Change: Add passive IT/IoT/OT DPI asset classification and host discovery

## Why

Issue #7954 extends `serviceradar-netprobe` from basic L7 protocol labeling and passive L2 ARP/NDP census into multi-signal passive asset classification and unmanaged host discovery across IT, IoT, and OT/ICS/BMS networks (related: #3884, #3452, #3474).
Once #3884 replaces `XDP_REDIRECT` on default-route NICs with bidirectional TC ingress+egress tapping (`netprobe_tc_packet_tap` -> `PacketTapConsumers` -> `AfXdpClassifierRuntime`), ordinary single-NIC hosts running `serviceradar-agent` can safely inspect bounded packet prefixes alongside dedicated SPAN/mirror interfaces without risking connectivity loss, provided hard CPU, memory, copy-budget, and privacy invariants are enforced.

## What Changes

- **Phase 0 -- Prerequisite alignment and single-NIC host overhead benchmark gate**: Define non-negotiable eBPF/userspace resource invariants (`TC_ACT_OK` tap only, eBPF early-exit, atomic per-flow `redirect_budget <= 16`, `TAP_SNAPLEN <= 2048` B, bounded `128 KiB/CPU` perf ring, non-blocking drop semantics, per-CPU poll fairness, Visibility Profile CPU/event-rate controls) and add a reproducible single-NIC Linux benchmark gate (`iperf3` throughput, HTTP p99 latency, CPU%, RSS, ring drops) before any dissector ships default-on.
- **Phase 1 -- High-signal IT and IoT passive dissectors and unified rule pack**: Add bounded, zero-panic, payload-validated passive dissectors for DHCPv4/v6 (Options 55/60/12/61 and v6 equivalents), SSDP/UPnP, NetBIOS/NBNS, LLMNR, IPP/JetDirect, RTSP/ONVIF, SIP/SDP, and passive SNMP (`sysDescr`/`sysObjectID`), fused with MAC OUI, mDNS, p0f, TLS JA4/JA4S, SSH HASSH, Recog, and Satori through a single versioned JSON classification rule pack with a SHA-256 digest (IEEE OUI lookup stays in core `MacVendor`).
- **Phase 2 -- Clean-room OT/ICS/BMS passive dissectors**: Add specification-driven dissectors for Modbus TCP (FC 43/14 Device Identification), EtherNet/IP & CIP (`ListIdentity` / `GetAttributeSingle`), BACnet/IP (`Who-Is` / `I-Am` / `ReadProperty`), Siemens S7comm/S7comm+ (SZL), OPC UA (`GetEndpoints`), DNP3, IEC 60870-5-104, PROFINET DCP (L2 `0x8892`), and CEA-852/LonWorks (#3452). Document the clean-room external public-PCAP validation workflow (Netresec, Wireshark SampleCaptures, CISA/INL, S4x used strictly for offline verification; all committed tests and fuzz seeds are synthetic).
- **Phase 3 -- Passive host discovery, DIRE-safe property promotion, API/SRQL, and UI/Atlas**: Introduce a structured `serviceradar.netprobe.asset_classification.v1` `DiscoveryEnvelope` schema (forwarded verbatim by `go/pkg/agent/netprobe/addon_pump.go` with zero Go agent changes), register it in `ServiceRadar.Inventory.DiscoverySchemaRegistry` before `netprobe` begins emitting it (Phase 1/2 classify locally without emitting), enforce DIRE safety (`SourcePolicy`, zero hostname matching, observer `agent_id` exclusion, randomized-MAC non-anchoring, and `AttributeStrength`/`RankedAttributeWrite` ranking with passive vendor capped at `oui` rank `2` plus structured `metadata.passive_classification` from the first Phase 3 write so authoritative integrations always outrank passive DPI and OUI lookup remains solely in core `MacVendor`), expose API-first JSON endpoints and SRQL `in:devices` fields (`device_class`, `purdue_level`, `vendor_name`, `model`, `firmware_version`, `observed_protocols`, `classification_confidence`, `classification_pack_version`, `classification_evidence`), and surface classifications across Inventory, Device Details Network Visibility, Visibility Profiles settings, and Atlas topology badges/filters.
- Keep `DpiEvent` strictly privacy-minimal (5-tuple, protocol, confidence, dissector ID, timestamp) and require explicit `AshPaperTrail`-audited `VisibilityProfile.dpi.capture.*` opt-ins (default `false`) before parsing, caching, or emitting identifying free-text fields such as DHCP Option 12 hostnames, Option 60 strings, FQDNs, serial numbers, or HTTP URIs (including IPP `/ipp/` paths); default classification uses non-identifying protocol and option-code signals.

## Non-Goals

- No active probing, port scanning, or Nmap-style packet transmission.
- No replacement of authoritative inventory integrations (Armis, NetBox, Proxmox, AWX, SNMP, Endpoint Agent) or active mapper polling.
- No `XDP_REDIRECT` attachment on default-route interfaces.
- No committing of raw third-party PCAPs, live captures, or copied vendor/customer identifiers into git.
- No breaking change to existing `god_view_nif` / Atlas numeric `device_class` bitmap filters carrying OCSF `type_id` values.

## Impact

- Affected specs: `host-network-visibility`, `network-discovery`, `device-identity-reconciliation`, `device-inventory`, `srql`, `build-web-ui`
- Affected code:
  - `rust/netprobe/ebpf/src/lib.rs` (early-exit allowlist for optional L2 PROFINET DCP `0x8892`, tap budget integration with #3884)
  - `rust/netprobe/src/{dpi.rs,dpi/dhcp.rs,dpi/*,classifier/*,fingerprint.rs,os_matcher.rs,runtime_config.rs,ebpf_runtime.rs,af_xdp_classifier.rs}`
  - `rust/netprobe/benches/` (extend `af_xdp_cpu.rs` / `census_decode_cpu.rs` patterns with passive classification and single-NIC overhead harnesses)
  - `proto/agent/netprobe/v1/netprobe.proto` (additive `AssetClassificationBatch` / config fields; `DpiEvent` unchanged)
  - `addons/netprobe/{addon.yaml,config.schema.json}`
  - `elixir/serviceradar_core/lib/serviceradar/inventory/{discovery_schema_registry.ex,discovery_ingestor.ex,discovery/decoders/,device_enrichment_rules.ex,passive_fingerprint_payload.ex,device_discovery_ingestor.ex,visibility_profile.ex}`
  - `elixir/serviceradar_core/lib/serviceradar/inventory/sync/{source_policy.ex,attribute_strength.ex,ranked_attribute_write.ex,device_records.ex,enrichment.ex,mac_vendor.ex}`
  - `elixir/serviceradar_core/lib/serviceradar/agent_config/compilers/visibility_compiler.ex`
  - `rust/srql/src/{models/inventory.rs,query/devices.rs}`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/{device_live/visibility_components.ex,settings/visibility_profiles_live/}`
  - `elixir/web-ng/lib/serviceradar_web_ng/topology/bitmap_source.ex` and `elixir/web-ng/native/god_view_nif/src/bitmap_index.rs`
  - Note: `go/pkg/agent/netprobe/addon_pump.go` forwards opaque `TelemetryBatch` payloads verbatim and requires no changes; `go/pkg/agent/netprobe/translator.go` remains behavior-pinned for existing callers.
- Related pending changes: coordinates with `add-host-network-visibility-sidecar` (privacy-by-default and `VisibilityProfile.dpi.capture.*` opt-ins) and `add-passive-device-census` (ARP/NDP on-segment anchoring and DHCP identity notes) without modifying their pending delta files.

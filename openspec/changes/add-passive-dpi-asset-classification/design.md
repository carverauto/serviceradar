## Context

ServiceRadar already has the core plumbing for passive host visibility, but each piece operates in isolation or stops short of structured asset classification:

- **Kernel capture and runtime** (`rust/netprobe/ebpf/src/lib.rs`, `rust/netprobe/src/ebpf_runtime.rs`, `rust/netprobe/src/af_xdp_classifier.rs`):
  - On `origin/staging`, `netprobe_xdp_ingress` performs `XDP_REDIRECT` into an `XSKMAP`, so `ebpf_runtime.rs` disables packet capture, DPI, and fingerprinting on any interface carrying the host default route (`is_default_route_interface`) and falls back to `start_census_only` (`netprobe_tc_ingress` only, returning `TC_ACT_OK`).
  - Existing maps use bounded sizes (`DEFAULT_REDIRECT_BUDGET = 16`, `L2_SEEN_MAX_ENTRIES = 8192`, `MDNS_SEEN_MAX_ENTRIES = 8192`, 1 MiB `RingBuf` maps for `flow_events`, `tcp_syn_signatures`, `l2_observations`, `mdns_observations`).
  - Work under #3884 introduces bidirectional TC ingress+egress tapping (`netprobe_tc_packet_tap` -> `PacketTapConsumers` -> `AfXdpClassifierRuntime`) with `TC_ACT_OK` so single-NIC default-route hosts can inspect bounded packet prefixes without black-holing connectivity. This proposal depends on #3884 as the single-NIC packet transport layer.
- **Userspace dissectors and fingerprint engines** (`rust/netprobe/src/`):
  - `dpi.rs` (`DpiPipeline::phase2()`) runs 11 basic dissectors (HTTP/1.x, HTTP/2 cleartext, TLS SNI, DNS, DHCPv4, DHCPv6, SSH, FTP, QUIC, MQTT, BitTorrent) and returns only the single highest-confidence `DpiEvent` per packet.
  - `dpi/dhcp.rs` parses DHCPv4/v6 headers, message type, option order, and Option 55/ORO parameter request lists, while discarding Option 60 vendor class values and Option 12 hostnames (verified by `parses_dhcpv4_option_presence_without_option_values`).
  - `mdns.rs` implements a bounds-checked, backward-pointer-only DNS-SD parser with a closed `TXT_KEY_ALLOWLIST` and explicit model-ambiguity suppression (`ambiguous_model`).
  - `fingerprint.rs`, `os_matcher.rs`, `ja4.rs`, `hassh.rs`, `recog.rs`, and `satori.rs` provide license-clean (`serviceradar-license-clean/1`) OS and banner matching with agreement/disagreement tracking.
  - `census.rs` decodes `L2ObservationRecord` (ARP/NDP), enforces `SegmentScope` (rejecting off-segment routed frames), flags locally administered MACs (`is_locally_administered()`), and trips `CensusWatchdog` if kernel suppression fails.
  - `runtime_config.rs` gates events per device binding (`DpiEventGate`, `FingerprintEventGate`) with sample-interval rate limiting.
  - `benches/` already contains `af_xdp_cpu.rs` and `census_decode_cpu.rs` CPU/RSS benchmark binaries.
- **Agent transport** (`go/pkg/agent/netprobe/addon_pump.go`, `translator.go`):
  - `AddonPump` streams opaque `addonpb.TelemetryBatch` payloads from `netprobe`'s `AddonService` socket straight into the agent telemetry buffer; new `DiscoveryEnvelope` schemas require zero Go agent binary changes.
  - `translator.go` remains pinned to legacy golden fixtures for existing callers.
- **Core ingestion, ranking, and enrichment** (`elixir/serviceradar_core/lib/serviceradar/inventory/`):
  - Native `netprobe` observations enter via `DiscoveryIngestor` (which stamps `agent_id`, `gateway_id`, `partition`, `source`, and `identity_source` from gateway-attested metadata and `DiscoverySchemaRegistry`, never from the payload) -> `SyncIngestorQueue` -> `SyncIngestor`.
  - Wasm plugin discovery envelopes enter via `DeviceDiscoveryIngestor`, sharing the same downstream `SyncIngestor`, `SourcePolicy`, `Ids`, `AttributeStrength`, and `RankedAttributeWrite` contracts.
  - `DiscoverySchemaRegistry` currently registers `serviceradar.netprobe.census.v1` (`:passive_census`), `mdns.v1`, `fingerprint.v1`, `dpi.v1`, and `process.v1` (`:enrichment_only`).
  - `DeviceEnrichmentRules` loads YAML rule packs from `priv/device_enrichment/rules/*.yaml` and `/var/lib/serviceradar/rules/device-enrichment/*.yaml` under bounded `YAMLDocument.decode/2` limits and runs during `DeviceRecords.build_device_upsert_records/2`.
  - `Enrichment.merge_classification_metadata/2` already persists `classification_source`, `classification_rule_id`, `classification_confidence`, and `classification_reason`.
  - `AttributeStrength` and SQL `platform.sr_attribute_write_accepted/4` enforce single-valued attribute precedence for `name`, `vendor`, `type`, `integration_type`, and `management_device_id`.
- **Config, query, and UI** (`visibility_profile.ex`, `visibility_compiler.ex`, `rust/srql/src/`, `elixir/web-ng/`):
  - `VisibilityProfile` (with `AshPaperTrail` versioning) targets devices via SRQL and compiles `dpi` protocol allowlists in `VisibilityCompiler.@dpi_protocol_aliases`.
  - `rust/srql/src/models/inventory.rs` (`DeviceRow`) and `rust/srql/src/query/devices.rs` serve `in:devices`.
  - `visibility_components.ex` renders the Device Details Network Visibility card and `@dpi_protocols`.
  - `visibility_profiles_live/form_state.ex` mirrors the closed DPI protocol list in Settings.
  - `elixir/web-ng/lib/serviceradar_web_ng/topology/bitmap_source.ex` and `elixir/web-ng/native/god_view_nif/src/bitmap_index.rs` already define a facet named `"device_class"` whose values are numeric OCSF `type_id` strings (for example, `"10"` for Switch).

## Goals / Non-Goals

- Goals:
  - Classify IT, IoT, and OT/ICS/BMS assets passively from bounded packet prefixes on both single-NIC default-route hosts (via #3884) and dedicated SPAN/mirror interfaces.
  - Guarantee hard, measured bounds on host throughput, tail latency, CPU%, memory, and ring drops before any dissector ships default-on.
  - Fuse multi-protocol signals (DHCP, SSDP, NBNS, LLMNR, IPP/JetDirect, RTSP/ONVIF, SIP/SDP, passive SNMP, OT protocols, mDNS, p0f, JA4/JA4S, HASSH, Recog, Satori, plus IEEE OUI solely in core `MacVendor`) through one versioned JSON classification rule pack with a SHA-256 digest.
  - Discover and classify unmanaged on-segment hosts safely through DIRE, `SourcePolicy`, and ranked attribute provenance without over-merging or overriding authoritative sources.
  - Preserve privacy-by-default and align cleanly with `add-host-network-visibility-sidecar` and `add-passive-device-census`.
  - Expose all classifications and evidence API-first, queryable in SRQL, and visible in Inventory, Device Details, Visibility Profiles, and Atlas.
- Non-Goals:
  - Active probing or transmitting packets to identify devices.
  - Replacing authoritative CMDB/NMS/EDR/SNMP integrations.
  - Capturing packet payloads, HTTP URIs, credentials, SNMP community strings, phone numbers, or arbitrary free-form DNS/TXT values by default.
  - Modifying the existing `DpiEvent` privacy-minimal wire contract.
  - Shipping third-party PCAPs or live captures in the repository.

## Decisions

### D1: Hard Host-Performance and Safety Invariants

Every agent host running `serviceradar-netprobe` MUST satisfy these non-negotiable invariants:

1. **Zero black-holing or forwarding delay**: Default-route NICs attach TC `TC_ACT_OK` tapping only (via #3884 `netprobe_tc_packet_tap`), never `XDP_REDIRECT`.
2. **eBPF early-exit in the packet-prefix tap**: In the payload tap (#3884 `netprobe_tc_packet_tap`), every packet exits immediately with zero prefix copy and zero ring reserve when it is non-IP, non-TCP/UDP, or zero-payload; the only exemption is L2 PROFINET DCP (EtherType `0x8892`) when `profinet_dcp` is enabled on that interface's allowlist. This invariant scopes only the payload tap: existing metadata-only programs keep their current behavior, including ARP/NDP census observations and payload-free TCP SYN signatures written to `TCP_SYN_SIGNATURES` for p0f.
3. **Atomic per-flow copy ceiling**: Maintain an atomic per-flow `redirect_budget` (default `<= 16` packets per flow, adaptively scaled down to `1` under CPU pressure) and `TAP_SNAPLEN <= 2048` B. An elephant flow copies at most `~32 KiB` total across its lifetime.
4. **Bounded memory and non-blocking drop semantics**: Use a fixed per-CPU perf ring (`128 KiB/CPU`) with non-blocking output. On ring-full or queue-full pressure, drop silently in the kernel path while incrementing a per-CPU drop counter; never spin, block, or stall packet delivery.
5. **Bounded per-CPU poll fairness**: Userspace readers drain at most `N` frames per CPU per poll quantum in round-robin order before re-checking the stop flag, preventing a hot CPU from starving other CPUs or delaying graceful shutdown (extending the census shutdown fix).
6. **Zero-panic, O(1), bounded-parse dissectors**: Each dissector operates strictly on the snapped slice (`<= 2048` B) with checked arithmetic, no recursion, no backtracking regexes, hard loop/hop caps (following `mdns.rs` `MAX_NAME_JUMPS = 8`), and zero panics on arbitrary bytes. Dissector crates/modules carry unit tests covering every truncated prefix (`0..len`), fuzz harness targets (`cargo-fuzz` / libFuzzer or deterministic property fuzzing), stack-frame size assertions, and allocation ceilings on the hot path.
7. **Visibility Profile resource controls**: Extend `VisibilityProfile.dpi` with per-profile controls: `enabled`, `protocols` (explicit allowlist), `max_events_per_sec` (userspace token bucket per profile), `cpu_budget_pct` (feeds adaptive sampling budget scaling down to `1` packet/flow), and `sample_interval_ms`. Changes are audited via `AshPaperTrail` and enforced at runtime in `runtime_config.rs` (no restart required for toggling dissectors or lowering budgets).
8. **Mandatory Phase 0 single-NIC overhead benchmark gate**: Before shipping any new dissector default-on, extend `rust/netprobe/benches/` and execute a repeatable single-NIC Linux benchmark comparing (a) netprobe attribution-only baseline vs (b) #3884 TC tap + Phase 1 dissectors enabled under synthetic line-rate load. Gate thresholds (proposed starting targets, refined with Phase 0 baseline measurements):
   - Sustained `iperf3` TCP throughput regression: `<= 2%`
   - HTTP request p99 latency delta: `<= 1.0 ms` (or `<= 5%`, whichever is larger)
   - Added netprobe steady-state CPU share: `<= 2%` of one core at baseline office/LAN mix, capped by `cpu_budget_pct` under flood
   - Added netprobe RSS: `<= 32 MiB` above baseline (bounded LRU caches + fixed perf ring)
   - Zero kernel packet drops on the host NIC stack; bounded ring-drop counter increment under synthetic flood with clean recovery

### D2: Separate Structured Classification Schema from Privacy-Minimal `DpiEvent`

`DpiEvent` MUST remain strictly minimal (5-tuple, protocol, confidence, dissector ID, timestamp) so existing consumers and privacy guarantees in `add-host-network-visibility-sidecar` remain untouched.

Instead, introduce a new protobuf payload `AssetClassificationBatch` carried in `DiscoveryEnvelope` under schema `serviceradar.netprobe.asset_classification.v1`:
- Forwarded verbatim by `go/pkg/agent/netprobe/addon_pump.go` (zero Go agent changes).
- Registered explicitly in `ServiceRadar.Inventory.DiscoverySchemaRegistry` (`source: "passive-netprobe"`, `identity_source: "netprobe_asset_classification"`, `policy_class: :enrichment_only`, `subject: :observed_host`, `decoder: Decoders.AssetClassification`).
- Decoded in Elixir alongside `Decoders.{Census,Mdns,Fingerprint,Dpi,Process}` with `DiscoveryIngestor` stamping attested `agent_id`, `gateway_id`, and `partition_id` (never read from the payload).
- Carries per-host fused classification observations (bounded per-window emission coalescing, keyed by `(interface_index, anchor_key, classification_digest)` so chatty hosts emit on change or refresh interval, modeled on the census 60s refresh window).
- Includes `rule_pack_version` / `rule_pack_sha256` and `dropped_since_last` so core and operators can detect stale packs or ring pressure.

### D3: Privacy-by-Default and Alignment with `add-passive-device-census`

There is an intentional tension between `rust/netprobe/src/dpi/dhcp.rs` (which currently discards Option 60 and Option 12 values) and `add-passive-device-census` (which proposed retaining `chaddr`, Option 12 hostname, and Option 60 string for census inventory). This design resolves both cleanly without weakening `add-host-network-visibility-sidecar`:

- **Identifying free-text fields are gated before parsing**: DHCPv4 Option 12 Hostname, Option 60 Vendor Class string, and Option 61 Client ID; DHCPv6 Option 16 Vendor Class data and Option 39 FQDN; NBNS names; LLMNR QNAMEs; SSDP `USN` UUIDs; OT serial numbers; OPC UA full URLs; PROFINET NameOfStation; and payload-identifying fields (SNI, DNS QNAME, HTTP Host/URI, including IPP-over-HTTP `/ipp/` request paths). Each is skipped by a bounded length walk and is never copied, parsed, matched, cached, logged, or emitted unless its controlling `VisibilityProfile.dpi.capture.<field>` boolean is explicitly `true` (default `false`, audited via `AshPaperTrail`).
- **Default classification uses permitted non-identifying signals**: protocol framing and message types, DHCP option presence/order, Option 55 PRL and DHCPv6 ORO, DHCPv6 DUID type and vendor enterprise number, NBNS service suffix bytes, SSDP device-type tokens and `SERVER` product tokens, binary IPP and `@PJL` product attributes, allowlisted ONVIF `hardware` scopes, SIP `Server`/`User-Agent` product tokens, SNMP `sysDescr`/`sysObjectID`, and OT vendor/device-type/product-code/revision fields. Dissectors evaluate these locally against the rule pack.
- By default, **raw sensitive strings do not leave `netprobe`**: `AssetClassificationBatch` emits only normalized classification attributes (`device_class`, `vendor_name`, `model`, `os_family`, `firmware_version`, `purdue_level`, `role`, `observed_protocols`, `confidence`, `matched_rule_ids`, `evidence_sources` referencing family + rule ID, never raw URIs, credentials, SNMP community strings, phone numbers, SIP URIs, or arbitrary DNS/TXT payloads).
- When an operator enables a `dpi.capture.<field>` flag, that field MAY be parsed, matched against the rule pack, and emitted in `AssetClassificationBatch`; with the flag `false` it contributes neither evidence nor wire output.
- Hostnames (DHCP Option 12, mDNS instance names, NBNS names, PROFINET NameOfStation) are strictly display/attribute hints at `:observed` strength and MUST NEVER be used as identity or merge keys.
- `DpiPipeline::analyze_packet_with_fingerprints` continues to produce minimal `DpiEvent` records; a sibling `analyze_packet_for_classification` (or optional collector sink) feeds the host-signal cache so `DpiEvent` stays unchanged and `does_not_emit_uri_or_dns_names` remains green.

### D4: Phase 1 High-Signal IT and IoT Passive Dissectors

Every dissector requires structural protocol validation (never port-only matching) and runs only when listed in the active profile's `dpi.protocols`:

| Protocol | Transport / Ports | Dissector ID | Extracted Internal Signals | Default Wire Output | False-Positive Guard |
| --- | --- | --- | --- | --- | --- |
| DHCPv4 | `udp/67,68` | `dhcpv4_asset` | `chaddr`, msg type, option presence/order, Option 55 PRL; Option 60 Vendor Class, Option 12 Hostname, and Option 61 Client ID skipped unless their `dpi.capture.*` flag is enabled | Matched rule class/vendor/model/OS, Option 55 CSV hash/fingerprint ID, `observed_protocols: ["dhcp"]`; raw Op12/Op60/Op61 only on opt-in | Magic cookie `[99,130,83,99]`, TLV bounds, valid msg type |
| DHCPv6 | `udp/546,547` | `dhcpv6_asset` | Msg type, Option 1 DUID type/enterprise, Option 6 ORO, Option 16 enterprise ID; Option 16 vendor-class data and Option 39 FQDN skipped unless opted in | Matched rule class/vendor/model/OS, ORO ID, enterprise ID, `observed_protocols: ["dhcpv6"]`; raw strings only on opt-in | Valid msg type `1..=13`, TLV length bounds, enterprise length check |
| SSDP/UPnP | `udp/1900` | `ssdp_upnp` | `M-SEARCH`/`NOTIFY`/`200 OK`, `SERVER`, `ST`/`NT`, `USN` device-type token (UUID skipped unless opted in) | Matched vendor/model/class, UPnP device type token, `observed_protocols: ["ssdp"]` | Valid start-line + CRLF header block, bounded header count |
| NetBIOS/NBNS | `udp/137` | `nbns_role` | Header flags/counts, registration/node-status response, 1-byte service suffix (`<00>`, `<1b>`, `<1c>`, `<20>`) | Role hints (workstation, file server, domain controller), `observed_protocols: ["nbns"]`; name bytes skipped unless opted in | DNS-like 12-byte header, RFC 1002 32-byte half-ASCII encoding check |
| LLMNR | `udp/5355` | `llmnr_header` | Query/response flags, RR types (A/AAAA/PTR) | Protocol observation + responder flag, `observed_protocols: ["llmnr"]`; QNAME labels skipped unless opted in | RFC 4795 header rules + `mdns.rs` backward-only jump budget (`<= 8`) |
| IPP / JetDirect | `tcp/631,9100` | `ipp_jetdirect` | Binary IPP version/op/status framing; `@PJL INFO ID`/`STATUS` response tokens; HTTP `/ipp/` request paths matched only when the HTTP URI `dpi.capture.*` flag is enabled | `device_class: "printer"`, matched vendor/model, `observed_protocols: ["ipp"]` or `["jetdirect"]` | Valid IPP version `1.x/2.x` + op/status or `@PJL` prefix (reject arbitrary TCP/9100 bytes) |
| RTSP / ONVIF | `tcp/554,8554`, `udp/3702` | `rtsp_onvif` | RTSP `Server` header & status/method line; WS-Discovery `ProbeMatches` `Types` & allowlisted `onvif://` `hardware`/`name` scopes | `device_class: "ip_camera"` / NVR, matched vendor/model/firmware, `observed_protocols: ["rtsp"]` or `["onvif"]` | Strict `RTSP/1.0` framing or XML prefix scan (`Types`/`Scopes` allowlist, no DOM heap blowup) |
| SIP / SDP | `udp,tcp/5060,5061` | `sip_sdp` | SIP/2.0 `Server`/`User-Agent` (reusing `fingerprint.rs` + Recog/Satori); SDP `m=audio`/`m=video` media presence | `device_class: "voip_phone"` / PBX / video endpoint, matched vendor/model/firmware; no phone numbers or SIP URIs | Valid `SIP/2.0` request/response start-line |
| Passive SNMP | `udp/161,162` | `snmp_passive` | Bounded non-recursive ASN.1/BER TLV decode (max depth 4) of GetResponse/Trap varbinds for `sysDescr` (`1.3.6.1.2.1.1.1.0`) and `sysObjectID` (`1.3.6.1.2.1.1.2.0`) | Matched vendor/model/OS/firmware/class via rule pack; community string skipped and never copied or emitted | Valid BER SEQUENCE tag/length within slice, version `0`/`1`, PDU tag `0xa2`/`0xa4`/`0xa7` |

Existing `mdns.rs`, `ja4.rs`, `hassh.rs`, `recog.rs`, `satori.rs`, and `p0f_matcher.rs` signals feed directly into the same host-signal cache without duplicating their parsers.

### D5: Versioned, Data-Driven Multi-Signal Classification Rule Pack

Both `netprobe` (edge classifier) and `DeviceEnrichmentRules` (core fusion) consume one versioned, declarative JSON rule-pack format (`schema_version: 1`, `pack_version`). Each pack file ships with a detached SHA-256 digest computed over the exact pack file bytes; the digest is not embedded in the JSON, so no canonical re-serialization is needed, and it is reported in `PingAck` and classification metadata. The pack carries no OUI table; IEEE OUI lookup stays solely in core `MacVendor`. The existing YAML device-enrichment rules remain a separate input and are not replaced by the JSON pack:

- **Bounded host-signal cache (Rust)**: Keyed by `(interface_index, anchor_key)` where `anchor_key` is the non-randomized L2 MAC on-segment (or IP only for enrichment-only records with no L2 MAC in the same frame), fixed maximum capacity (for example, `8192` entries per instance, LRU eviction of coldest entry), and configurable TTL (default `15m`). Stores normalized signal tokens only, never raw packets.
- **Independent evidence families**: Signals are grouped into orthogonal families (`ot_identity`, `snmp`, `dhcp`, `mdns`, `onvif`, `ssdp`, `l7_banner`, `tls_ja4`, `ssh_hassh`, `tcp_p0f`, `oui`, `l7_protocol`). Multiple packets from the same family update that family's slot rather than adding duplicate score weight, preventing chatty protocols from inflating confidence.
- **Weighted scoring and deterministic tie-breaking**:
  - Rules specify `id`, `enabled`, `priority`, `confidence` (0..100), `family_weights` / `match.{all,any}`, and `set.{device_class,purdue_level,vendor_name,model,os_family,firmware_version,type,type_id,role}`.
  - Match operators stay strictly bounded and non-backtracking: exact, ASCII case-insensitive prefix, token substring, integer equality, OID prefix (`sys_object_id_prefixes`), and membership in fixed-list enums. No arbitrary regexes in operator-supplied overrides.
  - Core `DeviceEnrichmentRules` decodes the JSON rule pack under bounded byte-size and nesting limits and rejects a pack whose SHA-256 over the exact file bytes does not match its detached digest. It continues decoding the existing YAML enrichment rules under `YAMLDocument.decode/2` memory/time/byte limits, including operator override files under `/var/lib/serviceradar/rules/device-enrichment/*.yaml`, unchanged.
  - Rule evaluation orders deterministically by `(-priority, rule_id)`.
- **Disagreement and ambiguity handling**:
  - Hardware/self-identifying families (`ot_identity`, `snmp`, opted-in `dhcp` Op60, unique `mdns` model, `onvif` hardware scope) outrank generic stack/OUI signals (`tcp_p0f`, `oui`, `l7_protocol`).
  - When two high-weight families disagree on `device_class` or `vendor_name`, both entries are preserved in `classification_evidence` (and flagged as `disagreement: true`), and overall confidence is capped below the corroborated ceiling (for example, `<= 65`) until resolved by stronger evidence.
  - Extending `mdns.rs`'s existing ambiguity rule: when a MAC reports multiple conflicting models within the TTL window, `model` is omitted rather than selecting the first sorted string.
- **License-clean corpus**: Bundled rules are authored cleanly from open specifications and license-verified corpora matching `serviceradar-license-clean/1`.

### D6: Phase 2 Clean-Room OT / ICS / BMS Dissectors

Phase 2 adds nine OT/ICS/BMS dissectors behind explicit Visibility Profile opt-in toggles (all off by default until benchmarked and validated):

| Protocol | Transport / Ports | Dissector ID | Extracted Identity / Role Signals | Role / Purdue Hint |
| --- | --- | --- | --- | --- |
| Modbus TCP | `tcp/502` | `modbus_tcp` | MBAP validation (`proto_id == 0`), FC profile, FC 43 / MEI 14 Read Device ID (`VendorName`, `ProductCode`, `MajorMinorRevision` -> firmware, `ModelName`) | Slave/server (PLC/RTU, Level 1) vs master/client (HMI/SCADA, Level 2) |
| EtherNet/IP & CIP | `tcp/44818`, `udp/44818,2222` | `ethernet_ip_cip` | `ListIdentity` (`0x0063`) and CIP `GetAttributeSingle` (`0x0E`, Identity Class `0x01`): ODVA Vendor ID, Device Type, Product Code, Revision, Product Name (serial skipped unless opted in) | PLC/Drive/HMI/Adapter (Level 1-2) |
| BACnet/IP | `udp/47808` | `bacnet_ip` | BVLC (`0x81`), NPDU, APDU `Who-Is`, `I-Am`, `ReadProperty`/`ReadPropertyAck`: ASHRAE Vendor ID, Object Type, Model Name, Firmware Revision, App Software Version | BMS/HVAC controller (Level 1-2) |
| Siemens S7comm / S7comm+ | `tcp/102` | `s7comm` | TPKT (`0x03 0x00`) + COTP + S7comm (`0x32`) / S7comm+ (`0x72`) header, SZL `0x0011` (Module ID) / `0x001C` (Component ID): PLC family, order code, firmware | PLC (S7-300/400/1200/1500, Level 1) |
| OPC UA | `tcp/4840` | `opc_ua` | Binary chunk header (`HEL`/`ACK`/`MSG`), `GetEndpoints` `ApplicationDescription` (product URI token, manufacturer prefix, server/client role; full URLs skipped unless opted in) | OPC UA Server (Level 1-2) vs Client (Level 2-3) |
| DNP3 | `tcp/20000`, `udp/20000` | `dnp3` | Link start (`0x05 0x64`), fixed-header CRC-16 check, `DIR` bit, function code profile | Outstation/RTU (Level 1) vs Master/SCADA (Level 2) |
| IEC 60870-5-104 | `tcp/2404` | `iec104` | Start (`0x68`), APDU length (`4..=253`), I/S/U frame type, ASDU type ID profile | Controlled RTU/IED (Level 1) vs Controlling SCADA (Level 2) |
| PROFINET DCP | L2 `0x8892` | `profinet_dcp` | FrameID `0xfefd..=0xfeff`, DCP Identify Response blocks (Vendor/Device ID, Device Vendor Value, Device Role bitmask; NameOfStation skipped unless opted in) | IO-Device/Controller/Supervisor (Level 1-2) |
| CEA-852 / LonWorks (#3452) | `udp/1628,1629` | `cea852_lonworks` | CEA-852 packet header version/type/length bounds + encapsulated LonTalk NPDU/APDU framing | BMS/HVAC/LonWorks node/router (Level 1-2) |

**Clean-room public-PCAP validation workflow**:
- Implementation MUST follow open RFC, IEC, ASHRAE, ODVA, PROFIBUS/PROFINET, and ANSI/CEA-852 specifications (including open references such as `izot/lon-stack-dx` / `izot/lon-stack-ex` for LonWorks). Do not copy GPL dissector implementations or vendor-proprietary SDK headers.
- External verification harness (run offline outside the repository) replays public ICS PCAP corpora -- Netresec public ICS PCAP list, Wireshark SampleCaptures, CISA/INL public captures, and S4x/ICS-Security-Tools -- strictly to verify header framing, field extraction accuracy, and false-positive rejection.
- **Hard repository rule**: No third-party PCAP bytes, customer captures, or real vendor MACs/serials/IPs/hostnames copied from public or live captures may ever be committed. All unit tests, integration tests, and fuzz seeds MUST be constructed from scratch as synthetic frames using documentation ranges (`192.0.2.0/24`, `198.51.100.0/24`, `00:00:5e:00:53:xx`, `*.example.com`).

### D7: Phase 3 Passive Host Discovery and DIRE-Safe Property Promotion

Both ingestion paths (`DiscoveryIngestor` for native `netprobe` envelopes and `DeviceDiscoveryIngestor` for Wasm plugin envelopes) converge on `SyncIngestor`, `SourcePolicy`, `Ids`, `AttributeStrength`, and `RankedAttributeWrite`:

1. **Identity safety invariants**:
   - **Never match or merge by hostname**: DHCP Option 12, NBNS, LLMNR, mDNS instance names, and PROFINET NameOfStation never enter `Ids` resolution or derived `integration_id` keys.
   - **Observer `agent_id` exclusion**: `SourcePolicy.observer_agent_source?/1` remains true for `netprobe_asset_classification` (as it already is for `netprobe_census`, `netprobe_mdns`, `netprobe_fingerprint`, and `netprobe_dpi`), so the collector's `agent_id` never collapses observed peers onto the collector device.
   - **Randomized MACs never anchor or merge**: `Mac.locally_administered_mac?/1` blocks locally administered MACs from anchoring canonical devices, keying `integration_id`, or triggering merges.
   - **On-segment gating**: Only observations passing `SegmentScope` (link-local or within an interface's configured subnet prefixes) may bind a source MAC to an IP; routed frames never attribute remote IPs to the gateway's MAC.
   - **Default `:enrichment_only`**: `serviceradar.netprobe.asset_classification.v1` is registered `:enrichment_only` by default. Arbitrary 5-tuple internet peers observed in DPI MUST NEVER mint device records.
2. **Opt-in unmanaged host discovery promotion**:
   - Normally, `netprobe-census` (ARP/NDP) anchors unmanaged on-segment devices and `netprobe_asset_classification` enriches them.
   - When an operator explicitly enables `VisibilityProfile.dpi.allow_passive_host_creation = true` (default `false`, audited via `AshPaperTrail`), `netprobe` MAY emit an accompanying on-segment presence observation only for a peer seen in an L2 broadcast or multicast frame (DHCPv4/v6 client messages, PROFINET DCP multicast, or broadcast/multicast OT discovery such as BACnet/IP `I-Am`) whose source MAC is an anchorable, non-randomized hardware MAC, whose frame passes `SegmentScope`, and whose bound IP (when present) satisfies `Address.rank(ip) > 0`, subject to `SourcePolicy.sufficient_to_create?/1`. A valid alias IP never substitutes for the MAC on this path. Unicast responses (for example Modbus FC 43/14 or a unicast `ListIdentity` reply) and unanchored, off-segment, or randomized-MAC sightings stay enrichment-only.
3. **Ranked attribute precedence (`AttributeStrength` and `RankedAttributeWrite`)**:
   - Authoritative integrations (Armis, NetBox, Proxmox, SNMP/mapper, manual operator edits) MUST always outrank passive DPI.
   - Today `AttributeStrength` defines:
     - `vendor`: `agent_software (1) < oui (2) < hardware (3) < manual (4)`
     - `type`: `agent_check_in (0) < generic (1) < observed (2) < snmp (3) < platform_inventory (4) < manual (5)`
     - `name`: `agent_check_in (0) < address_fallback (1) < observed (2) < automation_inventory (3) < snmp (4) < platform_inventory (5) < manual (6)`
   - Notice the gap on `vendor`: there is no tier strictly between `oui (2)` and authoritative `hardware (3)`. Passive DPI MUST NOT be tagged `hardware (3)`, or a spoofed packet could block or overwrite Armis/NetBox/SNMP.
   - **Settled decision (Q1)**: Passive DPI vendor writes, which begin in Phase 3 when the decoder is registered and emission is enabled, stay at `oui` (`strength: 2`) alongside structured `metadata.passive_classification` (carrying `device_class`, `vendor_name`, `model`, `firmware_version`, `observed_protocols`, `confidence`, and `evidence_sources`). No `platform.sr_attribute_write_accepted/4` or `attribute_provenance` JSONB migration is required by this change. Any future ladder shift (`passive_dpi: 3`, `hardware: 4`, `manual: 5`) is deferred to a follow-up change after Phase 3 and gated on evidence that passive DPI needs to outrank IEEE OUI while still remaining strictly below authoritative `hardware` and `manual`.
   - On `type`, passive DPI writes at `observed (2)`, strictly below `snmp (3)`, `platform_inventory (4)`, and `manual (5)`.
   - On `name`, any opted-in passive hostname writes at `observed (2)`, strictly below `automation_inventory (3)`, `snmp (4)`, `platform_inventory (5)`, and `manual (6)`.

### D8: Structured OCSF Properties, Purdue Taxonomy, and Atlas Facet Coexistence

- Closed passive `device_class` vocabulary (extensible via rule-pack schema updates):
  - IT/IoT: `printer`, `ip_camera`, `nvr`, `voip_phone`, `pbx`, `network_switch`, `router`, `firewall`, `nas`, `media_device`, `speaker`, `mobile`, `tablet`, `laptop`, `desktop`, `server`, `iot_sensor`, `medical_iot`, `unknown`.
  - OT/ICS/BMS: `plc`, `rtu`, `ied`, `hmi`, `scada_server`, `bms_controller`, `vfd_drive`, `io_adapter`, `opc_ua_server`, `historian`, `engineering_workstation`.
- Mapping to existing OCSF `type_id` / `type`: reuse standard OCSF values where defined (`Server = 1`, `Desktop = 2`, `Laptop = 3`, `Tablet = 4`, `Mobile = 5`, `Virtual = 6`, `IOT = 7`, `Firewall = 9`, `Switch = 10`, `Router = 12`, `Other = 99`) and preserve exact `device_class` semantics alongside optional `purdue_level` (`0..5`).
- Persisted attributes and bounded metadata:
  - Core columns (ranked): `vendor_name`, `model`, `type`, `type_id`.
  - Structured metadata (extending `Enrichment.merge_classification_metadata/2`): `classification_source`, `classification_rule_id`, `classification_confidence` (0..100), `classification_reason`, `classification_pack_version`, `device_class`, `purdue_level`, normalized `os_family`, `firmware_version`, `observed_protocols` (deduplicated sorted array, capped at 32 entries), and `classification_evidence` as defined in the [device inventory contract](specs/device-inventory/spec.md#requirement-ocsf-aligned-passive-classification-properties-and-purdue-taxonomy).
  - **Atlas coexistence**: `elixir/web-ng/lib/serviceradar_web_ng/topology/bitmap_source.ex` and `elixir/web-ng/native/god_view_nif/src/bitmap_index.rs` already use the bitmap facet key `"device_class"` for numeric OCSF `type_id` strings. To avoid breaking saved Atlas filters, keep `"device_class"` numeric in the existing bitmap facet and expose semantic passive classification in Atlas under a new additive facet key `"asset_class"` (plus badge rendering from `device_class` / `purdue_level`).

### D9: API-First Contract, SRQL, UI, and Visibility Profiles

- **API-first**: Add shared domain query/override helpers and RBAC-protected HTTP/JSON endpoints (`devices:read` for classification evidence inspection; `devices:write` for manual classification overrides that record `manual` rank in `attribute_provenance`; `visibility_profiles:read/write` for profile controls). Register any narrow-scoped client routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` if exposed to mobile/CLI clients.
- **SRQL (`in:devices`)**: Update `rust/srql/src/models/inventory.rs` (`DeviceRow`) and `rust/srql/src/query/devices.rs` to project and filter `device_class`, `purdue_level`, `vendor_name`, `model`, `firmware_version`, `observed_protocols`, `classification_confidence`, `classification_pack_version`, and `classification_evidence` (backing `observed_protocols` and `device_class` filters with appropriate JSONB/expression indexes).
- **Device Details (`visibility_components.ex`)**: Extend `@dpi_protocols` for Phase 1/2 protocols and add a Classification Summary card using the [shared Inventory and Device Details display requirements](specs/build-web-ui/spec.md#requirement-inventory-and-device-details-passive-classification-surfacing).
- **Inventory UI**: Display `device_class` badge, `vendor_name`/`model`, observed protocol chips, and confidence indicator, with SRQL filter presets for OT/IoT/IT classes.
- **Visibility Profiles (`visibility_profiles_live/` + `visibility_compiler.ex` + `addons/netprobe/config.schema.json`)**: Mirror the expanded protocol list grouped into IT/IoT and OT/ICS/BMS, plus `cpu_budget_pct`, `max_events_per_sec`, `allow_passive_host_creation`, and `dpi.capture.*` opt-ins. All defaults remain conservative (OT protocols and `allow_passive_host_creation` and `dpi.capture.*` off by default).

### D10: Risks / Trade-offs and Migration / Rollback

- **Host CPU/latency impact on single-NIC agents**: Mitigated by #3884 `TC_ACT_OK` tapping, eBPF early-exit, `redirect_budget <= 16` (scaled to 1 under pressure), `128 KiB/CPU` non-blocking perf ring, bounded poll fairness, and the mandatory Phase 0 benchmark gate.
- **False positives on non-standard ports or binary payloads**: Mitigated by mandatory structural header validation, multi-family evidence scoring, disagreement capping, and synthetic negative tests.
- **Over-merge or phantom devices**: Mitigated by `:enrichment_only` default, `SegmentScope`, non-randomized MAC requirement, zero hostname matching, and observer `agent_id` exclusion.
- **Privacy leakage**: Mitigated by keeping `DpiEvent` minimal, skipping identifying free-text fields before parsing unless opted in, closed allowlists, and `AshPaperTrail`-audited opt-ins.
- **Attribute rank regression during rollout**: Avoided by keeping Phase 3 passive vendor writes at `oui` (`strength: 2`) plus structured `metadata.passive_classification` (no SQL ladder migration); any future follow-up shift requires an atomic reversible migration.
- **Rollback**: Operators can disable individual dissectors, `allow_passive_host_creation`, or capture opt-ins at runtime via `VisibilityProfile` without restarting agents. Code rollback disables `serviceradar.netprobe.asset_classification.v1` emission with zero impact on `netprobe-census`, `netprobe-mdns`, or `flow_attribution`.

## Migration Plan

1. Merge #3884 TC bidirectional packet tap prerequisite.
2. Execute Phase 0 benchmark harness and record baseline single-NIC overhead numbers.
3. Land Phase 1 dissectors behind `VisibilityProfile` opt-in (default off), classifying into the local host-signal cache only with no `serviceradar.netprobe.asset_classification.v1` emission; verify on synthetic suites, fuzzers, and single-NIC benchmark gate before flipping any IT/IoT dissector default-on.
4. Land Phase 2 OT/ICS/BMS dissectors behind explicit opt-in (default off), still without envelope emission; run external clean-room public-PCAP validation harness offline and confirm zero synthetic-test contamination.
5. Land Phase 3: register the `serviceradar.netprobe.asset_classification.v1` decoder in `DiscoverySchemaRegistry` before or with enabling `netprobe` emission (an unregistered schema is dropped by `DiscoveryIngestor`), then ingestion, SRQL/API endpoints, Inventory/Device Details/Visibility Profile UI, and Atlas `asset_class` facet (an `AttributeStrength` vendor-rank migration is left to a follow-up change, only if passive DPI must outrank IEEE OUI).

## Settled Decisions

1. **Q1 -- `AttributeStrength` vendor ladder**: Keep passive vendor writes at `oui` (`strength: 2`) plus structured `metadata.passive_classification`. Passive vendor writes begin in Phase 3 with the decoder registration. No `sr_attribute_write_accepted/4` or `attribute_provenance` JSONB migration in this change; revisit in a follow-up change only if passive DPI needs to outrank OUI.
2. **Q2 -- Atlas facet naming**: Keep Atlas bitmap facet `"device_class"` numeric (`type_id`) and add additive `"asset_class"` for the semantic passive classification label so saved Atlas filters keep working unchanged.
3. **Q3 -- `allow_passive_host_creation` default**: Ship with `allow_passive_host_creation: false` (explicit opt-in per `VisibilityProfile`) so passive discovery never floods inventory on noisy or transit VLANs.
4. **Q4 -- OUI lookup ownership**: Delegate OUI lookup solely to core `MacVendor`. Keep `netprobe` lean with zero duplicate OUI table (the versioned JSON rule pack with its SHA-256 digest carries no OUI data); core fuses `MacVendor` with `netprobe`'s `serviceradar.netprobe.asset_classification.v1` evidence.

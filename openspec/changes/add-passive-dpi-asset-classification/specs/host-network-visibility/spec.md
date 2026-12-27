## ADDED Requirements

### Requirement: Bounded single-NIC passive tapping and resource invariants
`serviceradar-netprobe` MUST inspect traffic on default-route interfaces solely through non-blocking TC `TC_ACT_OK` tapping (via #3884 `netprobe_tc_packet_tap`) with eBPF early-exit, an atomic per-flow copy budget, a fixed per-CPU perf ring, and bounded per-CPU poll fairness.
Within the packet-prefix payload tap, non-IP frames, non-TCP/UDP packets, and zero-payload packets MUST exit in eBPF with zero prefix copy and zero ring reserve, except L2 PROFINET DCP `0x8892` frames when `profinet_dcp` is explicitly enabled for the interface. This early-exit invariant applies only to the payload tap; existing metadata-only processing (ARP/NDP census observations and payload-free TCP SYN signatures in `TCP_SYN_SIGNATURES`) MUST continue unchanged. The atomic per-flow `redirect_budget` MUST default to at most 16 packets per flow (adaptively scaling down to 1 under CPU pressure), `TAP_SNAPLEN` MUST be at most 2048 bytes, and the per-CPU perf ring MUST remain fixed at 128 KiB per CPU with silent non-blocking drops counted per CPU. Userspace readers MUST drain a bounded number of frames per CPU per poll quantum in round-robin order before re-checking shutdown flags.

#### Scenario: Default-route host never delays or drops forwarded traffic
- **WHEN** `serviceradar-netprobe` runs passive classification on a single-NIC host carrying the default route
- **THEN** the attached TC tap returns `TC_ACT_OK` without `XDP_REDIRECT`
- **AND** when the 128 KiB/CPU perf ring fills under a burst, excess samples are dropped silently with the per-CPU drop counter incremented while host packets continue forwarding

#### Scenario: Elephant flow copy ceiling holds
- **WHEN** a single TCP flow transfers 1 GiB across an observed interface
- **THEN** eBPF copies at most `redirect_budget` (<= 16) packet prefixes of at most 2048 bytes each for that flow
- **AND** subsequent packets of that flow exit in eBPF with zero copy

#### Scenario: Per-CPU poll fairness prevents starvation and shutdown hangs
- **WHEN** CPU 0 receives a sustained burst while CPU 1 holds a normal classification frame and a stop signal is sent
- **THEN** the reader advances across CPUs within a bounded per-CPU quantum so CPU 1 is still drained
- **AND** the reader exits cleanly without waiting for the burst to drain

### Requirement: Mandatory single-NIC host overhead benchmark gate
The project MUST pass a repeatable single-NIC Linux host overhead benchmark comparing attribution-only baseline against TC tapping with passive dissectors enabled before shipping any new dissector default-on.
The benchmark MUST report sustained `iperf3` TCP throughput delta, HTTP request p99 latency delta, steady-state netprobe CPU share, netprobe RSS delta, host NIC drops, and ring drop counts.

#### Scenario: Dissector exceeding overhead budget is blocked from default-on
- **WHEN** the single-NIC benchmark reports throughput regression, HTTP p99 latency delta, CPU share, or RSS above the documented Phase 0 gate thresholds
- **THEN** the affected dissector MUST remain opt-in (disabled by default) until optimized and re-measured

### Requirement: Zero-panic O(1) bounded dissectors with fuzz and allocation coverage
Every Phase 1 and Phase 2 passive dissector MUST parse only the snapped packet prefix (`<= 2048` B) using checked arithmetic, non-recursive control flow, bounded loops/jumps, and zero-panic error handling backed by structural payload validation.
Dissectors MUST NOT classify flows solely by port number. Each dissector MUST have synthetic unit tests covering valid frames, port-only false positives, every truncated prefix (`0..len`), fuzz targets, stack-frame bounds, and hot-path allocation checks.

#### Scenario: Arbitrary bytes and truncated prefixes never panic
- **WHEN** a dissector receives any truncated prefix of a valid frame or arbitrary fuzz bytes up to 2048 bytes
- **THEN** it returns cleanly without panicking, looping unboundedly, or overflowing stack or heap limits

#### Scenario: Port-only payload is rejected
- **WHEN** opaque random bytes arrive on TCP port 502, 631, 9100, or 554 without valid protocol framing
- **THEN** no Modbus, IPP, JetDirect, or RTSP classification event is emitted

### Requirement: Phase 1 IT and IoT passive dissectors
`serviceradar-netprobe` SHALL provide independently toggleable passive dissectors for DHCPv4/DHCPv6 (option presence/order, Options 55/ORO, DUID type and Option 16 enterprise number; Options 60/16 Vendor Class data, 12/39 Hostname/FQDN, and 61 Client ID only on opt-in), SSDP/UPnP (`SERVER`, `ST`/`NT`, `USN` type token), NetBIOS/NBNS (role suffixes), LLMNR (reusing `mdns.rs` jump limits), IPP/JetDirect (binary IPP or `@PJL`), RTSP/ONVIF WS-Discovery (`Server`, `Types`, allowlisted `onvif://` `hardware`/`name` scopes), SIP/SDP (`Server`/`User-Agent`, media presence), and passive SNMP (`sysDescr`/`sysObjectID` via bounded non-recursive BER decoding).
Community strings, SIP URIs, phone numbers, credentials, and non-allowlisted scopes MUST NOT be retained or emitted.
Identifying free-text fields (DHCP Option 12/39 hostnames and FQDNs, Option 60/16 vendor-class strings, Option 61 client IDs, NBNS names, LLMNR QNAMEs, SSDP `USN` UUIDs, OT serial numbers, OPC UA full URLs, and PROFINET NameOfStation) MUST NOT be parsed, matched, cached, or emitted unless the corresponding `VisibilityProfile.dpi.capture.*` flag is `true` (default `false`); classification MUST otherwise rely on permitted non-identifying protocol and option-code signals.

#### Scenario: Enabled DHCP dissector with default capture flags classifies from option codes only
- **WHEN** a DHCPv4 Discover packet carrying Option 55, an Option 60 vendor class string, and an Option 12 hostname for a synthetic printer is observed under a `VisibilityProfile` that enables `dhcpv4_asset` in `dpi.protocols` and leaves every `dpi.capture.*` flag at its default `false`
- **THEN** `netprobe` matches the Option 55 parameter request list and option order against the rule pack and records the normalized `device_class`, rule ID, and `evidence_sources` locally
- **AND** once Phase 3 enables classification emission, the observation includes those normalized results
- **AND** the Option 60 and Option 12 values are skipped without being parsed, matched, cached, or emitted

#### Scenario: Opted-in vendor class contributes evidence
- **WHEN** the same DHCPv4 Discover is observed under a `VisibilityProfile` that enables `dhcpv4_asset` and sets only the Option 60 `dpi.capture.*` flag to `true`
- **THEN** `netprobe` MAY match the Option 60 string against the rule pack locally and include it in the observation once Phase 3 enables emission
- **AND** Option 12 stays skipped unless its own flag is enabled

#### Scenario: Passive SNMP extracts sysObjectID and drops community string
- **WHEN** an SNMPv2c GetResponse carrying `sysDescr` and `sysObjectID` is observed on an enabled mirror interface
- **THEN** the BER decoder extracts only `1.3.6.1.2.1.1.1.0` and `1.3.6.1.2.1.1.2.0`
- **AND** the community string is skipped and never stored in logs, caches, or emitted observations

### Requirement: Phase 2 clean-room OT, ICS, and BMS passive dissectors
`serviceradar-netprobe` SHALL provide independently toggleable, default-off clean-room passive dissectors for Modbus TCP (`tcp/502`, FC profile and FC 43/MEI 14 Device Identification), EtherNet/IP & CIP (`tcp/44818`, `udp/44818,2222`, `ListIdentity` and `GetAttributeSingle`), BACnet/IP (`udp/47808`, `Who-Is`/`I-Am`/`ReadProperty`), Siemens S7comm/S7comm+ (`tcp/102`, COTP and SZL module/component identification), OPC UA (`tcp/4840`, `GetEndpoints`/`ApplicationDescription`), DNP3 (`tcp/udp 20000`, CRC-16 header check and role), IEC 60870-5-104 (`tcp/2404`, frame/ASDU profile and role), PROFINET DCP (L2 `0x8892` gated by per-interface eBPF allowlist flag), and CEA-852/LonWorks (`udp/1628,1629`, #3452).
All dissectors MUST be implemented solely from open specifications; external public ICS PCAP corpora (Netresec, Wireshark SampleCaptures, CISA/INL, S4x) MAY be used offline for validation only, and committed tests and fuzz seeds MUST contain only synthetic frames.

#### Scenario: Modbus FC 43/14 identifies vendor, product code, and firmware
- **WHEN** a synthetic Modbus TCP Read Device Identification response (`FC 43`, `MEI 14`) arrives from `192.0.2.50:502` with `modbus_tcp` enabled
- **THEN** the dissector supplies vendor, product code, firmware revision, and server/PLC role evidence to the local classifier for rule-pack matching
- **AND** no third-party PCAP bytes or real hardware serials appear in committed tests

#### Scenario: PROFINET DCP L2 tap obeys per-interface allowlist
- **WHEN** `profinet_dcp` is disabled on an interface
- **THEN** L2 EtherType `0x8892` frames exit in eBPF with zero copy

### Requirement: Versioned multi-signal classification rule pack and fusion engine
`serviceradar-netprobe` SHALL fuse signals from DHCP, SSDP, NBNS, LLMNR, IPP/JetDirect, RTSP/ONVIF, SIP/SDP, passive SNMP, OT dissectors, mDNS, p0f, TLS JA4/JA4S, SSH HASSH, Recog, Satori, and observed L7/OT protocols (delegating IEEE OUI lookup solely to core `MacVendor`) inside a bounded LRU host-signal cache using a versioned, declarative JSON classification rule pack (`schema_version`, `pack_version`) that carries no OUI table and ships with a detached SHA-256 digest computed over the exact pack file bytes.
Signals MUST be grouped into independent evidence families so repeated packets from one protocol cannot inflate confidence. Hardware/self-identifying families MUST outrank generic stack/OUI signals, conflicting high-weight families MUST preserve disagreement metadata and cap confidence, and conflicting models for the same MAC MUST omit `model` rather than pick arbitrarily. `PingAck` MUST report the loaded rule-pack version and digest.

#### Scenario: Repeated packets from one protocol do not inflate confidence
- **WHEN** 500 identical HTTP/1.x packets are observed from a single host with no other evidence families
- **THEN** the host's classification confidence reflects a single `l7_protocol` evidence family observation

#### Scenario: Conflicting evidence families cap confidence and record disagreement
- **WHEN** a host presents a high-weight `ot_identity` signal indicating a PLC and a conflicting high-weight `snmp` `sysObjectID` signal indicating a network switch
- **THEN** both signals remain in `evidence_sources`, disagreement is flagged, and confidence is capped per the rule-pack disagreement policy

#### Scenario: Generic stack evidence does not cap a self-identifying classification
- **WHEN** a host presents a high-weight `ot_identity` signal indicating a PLC and a `tcp_p0f` signal indicating a Linux network stack
- **THEN** `ot_identity` wins the classification without a disagreement cap

### Requirement: Visibility Profile controls for passive classification budgets
`VisibilityProfile` MUST expose explicit, `AshPaperTrail`-audited controls for passive classification dissectors, `max_events_per_sec`, `cpu_budget_pct`, `sample_interval_ms`, `allow_passive_host_creation`, and per-field `dpi.capture.*` opt-ins, enforced at runtime without requiring sidecar restart when disabling dissectors or lowering budgets.

#### Scenario: Lowering cpu_budget_pct scales adaptive sampling down
- **WHEN** an operator lowers `cpu_budget_pct` on a `VisibilityProfile` and netprobe exceeds that CPU budget over the sampling window
- **THEN** the runtime adaptively reduces `redirect_budget` down toward `1` packet per flow and records the audit entry in `visibility_profile_versions`

#### Scenario: Minimal DpiEvent wire contract remains unchanged
- **WHEN** passive asset classification is enabled alongside existing DPI rules
- **THEN** `DpiEvent` continues to carry only the 5-tuple, protocol, confidence, dissector ID, and timestamp without raw URIs, DNS names, or Option 12/60 values

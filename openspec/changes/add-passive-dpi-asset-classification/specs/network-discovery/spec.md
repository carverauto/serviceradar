## ADDED Requirements

### Requirement: Structured passive asset classification schema delivery
The system SHALL transport fused passive asset classification results from `serviceradar-netprobe` to core over the existing generic `DISCOVERY_V1` add-on channel in `DiscoveryEnvelope` payloads with schema `serviceradar.netprobe.asset_classification.v1`, forwarded verbatim by `go/pkg/agent/netprobe/addon_pump.go` with zero Go agent binary changes.
Core SHALL register `serviceradar.netprobe.asset_classification.v1` in `ServiceRadar.Inventory.DiscoverySchemaRegistry` with decoder `ServiceRadar.Inventory.Discovery.Decoders.AssetClassification`, `source: "passive-netprobe"`, `identity_source: "netprobe_asset_classification"`, `policy_class: :enrichment_only` by default, and `subject: :observed_host`. `DiscoveryIngestor` MUST stamp `agent_id`, `gateway_id`, and `partition_id` solely from gateway-attested metadata.

#### Scenario: New classification schema flows without agent modification
- **WHEN** `serviceradar-netprobe` emits a `serviceradar.netprobe.asset_classification.v1` `DiscoveryEnvelope` over `AddonService`
- **THEN** `AddonPump` forwards the batch unmodified to core
- **AND** `DiscoveryIngestor` decodes it via `Decoders.AssetClassification` and stamps attested collector identity before enqueuing

#### Scenario: Spoofed payload identity fields are ignored
- **WHEN** a classification payload embeds an arbitrary `agent_id`, `source`, or `partition_id`
- **THEN** `DiscoveryIngestor` ignores the payload values and stamps the attested metadata and registry policy

### Requirement: Coalesced per-host classification emission and drop reporting
`serviceradar-netprobe` SHALL coalesce passive classification emissions per `(interface_index, anchor_key, classification_digest)` using a bounded refresh window and MUST include `rule_pack_version`, `rule_pack_sha256`, and `dropped_since_last` on each batch.

#### Scenario: Stable classified host does not flood ingestion
- **WHEN** an unchanged host continues sending classified traffic inside the refresh window
- **THEN** no duplicate classification observation is emitted until its classification changes or the refresh window expires

### Requirement: Opt-in on-segment passive host discovery promotion
By default, `serviceradar.netprobe.asset_classification.v1` SHALL operate as `:enrichment_only` and MUST NOT mint new device records from passive traffic alone.
Only when an operator explicitly sets `VisibilityProfile.dpi.allow_passive_host_creation = true` MAY `netprobe` emit a companion on-segment presence observation, and only for a peer observed in an L2 broadcast or multicast frame (DHCPv4/v6 client messages, PROFINET DCP multicast, or broadcast/multicast OT discovery such as BACnet/IP `I-Am`) whose frame passes `SegmentScope`, whose source MAC is an anchorable non-randomized hardware MAC, and whose bound IP (when present) satisfies `Address.rank(ip) > 0`. A valid alias IP MUST NOT substitute for the MAC. Unicast responses, including OT identity responses such as Modbus FC 43/14, MUST remain enrichment-only. Routed off-segment 5-tuple peers MUST NEVER mint devices.

#### Scenario: Default mode does not create devices from classification events
- **WHEN** `allow_passive_host_creation` is `false` and passive DPI classifies an unknown peer at `198.51.100.40`
- **THEN** no new device row is created solely from the classification event

#### Scenario: Opt-in on-segment OT broadcast promotes unmanaged host
- **WHEN** `allow_passive_host_creation` is `true` and an on-segment BMS controller at `192.0.2.50` with burned-in MAC `00:00:5e:00:53:21` broadcasts a BACnet/IP `I-Am`
- **THEN** a companion on-segment presence observation passes `SourcePolicy.sufficient_to_create?/1` to create the unmanaged device and attach the passive classification

#### Scenario: Unicast OT response stays enrichment-only
- **WHEN** `allow_passive_host_creation` is `true` and an unknown on-segment PLC at `192.0.2.51` with burned-in MAC `00:00:5e:00:53:22` sends a unicast Modbus FC 43/14 response
- **THEN** no companion presence observation is emitted and no device row is created from that response

#### Scenario: Randomized MAC with a valid IP does not promote
- **WHEN** `allow_passive_host_creation` is `true` and an on-segment peer at `192.0.2.52` with locally administered MAC `02:00:5e:00:53:23` sends a DHCPv4 Discover broadcast
- **THEN** no companion presence observation is emitted and the sighting stays enrichment-only

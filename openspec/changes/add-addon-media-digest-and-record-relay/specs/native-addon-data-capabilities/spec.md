## ADDED Requirements

### Requirement: Media digest feed capability
The agent SHALL compute a `sr-au-v1` digest for each supported access unit passing through the shared camera relay uploader while a runner is subscribed. This covers sources from both native readers and Wasm streaming plugins. The agent SHALL stream the digests to subscribed add-ons using `StreamMediaDigests`. Entry fields are defined in the [add-on protobuf contract](../../../../../proto/agent/addon/v1/addon.proto). The [feed design](../../design.md#d2-feed-semantics) defines when a GAP has empty stream identifiers. The feed MUST NOT include media bytes.

#### Scenario: Add-on subscribed
- **WHEN** an add-on advertising `media-digest-feed:v1` is running while 50 streams are relayed
- **THEN** it receives entries for digestible access units across all 50 streams, subject to the feed bounds, without receiving media bytes

#### Scenario: No subscriber
- **WHEN** no add-on runner is subscribed
- **THEN** the agent computes no digests

### Requirement: Digest normalization and published vectors
Digests SHALL cover only VCL NAL units (H.264 types 1-5, H.265 types 0-31), hashed as received without start codes or length prefixes. Parameter sets, SEI, AUD and filler data are excluded. The repository MUST publish golden vectors for H.264 and H.265, Annex B and AVCC input, and B-frame ordering.

#### Scenario: Parameter sets rewritten downstream
- **WHEN** a recorder rewrites SPS, PPS or SEI units but leaves VCL NAL units unchanged
- **THEN** digests computed from the recorded media equal the fed digests

### Requirement: Digest feed never blocks relaying
The digest feed SHALL be bounded per add-on, and MUST NOT block, slow or alter relaying. When an add-on falls behind the bound, the agent MUST drop digest entries for it and report the losses as `GAP` entries as described in the [feed design](../../design.md#d2-feed-semantics). It MUST also send relay session start and stop entries.

#### Scenario: Slow add-on
- **WHEN** an add-on stops acknowledging feed frames
- **THEN** relaying continues unaffected, and when the add-on resumes it receives `GAP` entries with the dropped counts

### Requirement: Digest gap counts are upper bounds
While an add-on stays subscribed, the `GAP` counts it receives SHALL together be at least the number of entries missing from the feed, and MAY exceed it. The add-on protobuf contract MUST tell consumers to read a `GAP` as at most that many entries missing.

#### Scenario: Ack lost on disconnect
- **WHEN** an add-on receives a frame but the feed ends before its ack reaches the agent
- **THEN** the next feed call starts with `GAP` entries that count that frame's entries, even though the add-on received them

#### Scenario: Too many streams with losses
- **WHEN** more than 256 streams have unreported losses
- **THEN** losses on further streams are reported in one `GAP` with empty stream identifiers

### Requirement: Record relay capability
When the assignment's capabilities include `record-relay:v1` and the running add-on advertises it, the agent SHALL pull frames through `RelayRecords` from the add-on's durable spool. It SHALL append them to the edge spool as `serviceradar.addon.record` v1 records carrying opaque payloads of at most 256 KiB, and acknowledge cumulatively only after appending. Core SHALL publish each record's payload unmodified to `addons.records.<addon_id>.v1`, in the core-owned `ADDON_RECORDS` stream, with `Nats-Msg-Id` `<addon_id>:<agent_id>:<instance>:<seq>`.

#### Scenario: Uplink outage
- **WHEN** the agent's uplink is down for 2 hours while an add-on produces records
- **THEN** the records remain in the add-on spool or the agent edge spool, and every record is published once the uplink returns, each carrying its `seq` so consumers can restore per-instance order and discard duplicates

#### Scenario: Payload passthrough
- **WHEN** a record is published
- **THEN** its payload bytes on `addons.records.<addon_id>.v1` are identical to the bytes the add-on produced

### Requirement: Declared device access for add-ons
An add-on manifest MAY declare device nodes from an allowlist, initially `/dev/tpmrm0` and PC/SC access. The agent SHALL grant only the declared, allowlisted devices to a systemd-supervised add-on, through `DeviceAllow=` and supplementary groups. It MUST refuse to activate an add-on that declares a device outside the allowlist.

#### Scenario: TPM declared
- **WHEN** an add-on declares `/dev/tpmrm0`
- **THEN** its unit can open `/dev/tpmrm0`, and no other device node

#### Scenario: Disallowed device
- **WHEN** an add-on declares `/dev/mem`
- **THEN** activation fails with a device-not-allowed error

### Requirement: Add-on record consumers are explicit
The chart SHALL let operators map NATS identities to the add-on IDs whose record subjects they may consume (`addonRecords.consumers`), and SHALL render consumer grants on `ADDON_RECORDS` limited to those subjects. Without an entry, the chart MUST grant no external consumer access to the stream.

#### Scenario: Default chart
- **WHEN** the chart is rendered without `addonRecords.consumers`
- **THEN** the static user permissions test confirms that no external identity can consume `ADDON_RECORDS`

### Requirement: Access unit timing on the existing relay
For a subscribed add-on the agent SHALL forward the access unit's original PTS, clock rate in ticks per second and random access marker alongside the sr-au-v1 digest. Subscription SHALL NOT open a source or change the media uploaded to core.

#### Scenario: A subscriber follows an active relay
- **WHEN** the relay publishes a keyframe at 90000 ticks on a 90000 Hz track
- **THEN** the digest carries that PTS, clock rate and marker and the camera has one source session

#### Scenario: An older publisher omits the clock rate
- **WHEN** an access unit has a zero clock rate
- **THEN** consumers requiring precise timing treat timing and random access metadata as unavailable

#### Scenario: Offline consumer uses a binary codec tag
- **WHEN** the relay emits an access unit
- **THEN** it SHALL preserve the ASCII codec digest and also emit the binary codec digest from the same ordered VCL units, using one byte 0x01 for H.264 or 0x02 for H.265

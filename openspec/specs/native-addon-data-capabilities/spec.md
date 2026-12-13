# native-addon-data-capabilities Specification

## Purpose
Define the data capabilities a native add-on can declare: the media digest feed, the record relay to consumers, record returns from consumers, and access to named host devices.
## Requirements
### Requirement: Media digest feed capability
The agent SHALL compute a `sr-au-v1` digest for each supported access unit passing through the shared camera relay uploader while a runner is subscribed. This covers sources from both native readers and Wasm streaming plugins. The agent SHALL stream the digests to subscribed add-ons using `StreamMediaDigests`. Entry fields are defined in the [add-on protobuf contract](../../../proto/agent/addon/v1/addon.proto). The [feed design](../../changes/archive/2026-12-13-add-addon-media-digest-and-record-relay/design.md#d2-feed-semantics) defines when a GAP has empty stream identifiers. The feed MUST NOT include media bytes.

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
The digest feed SHALL be bounded per add-on, and MUST NOT block, slow or alter relaying. When an add-on falls behind the bound, the agent MUST drop digest entries for it and report the losses as `GAP` entries as described in the [feed design](../../changes/archive/2026-12-13-add-addon-media-digest-and-record-relay/design.md#d2-feed-semantics). It MUST also send relay session start and stop entries.

#### Scenario: Slow add-on
- **WHEN** an add-on stops acknowledging feed frames
- **THEN** relaying continues unaffected, and when the add-on resumes it receives `GAP` entries with the dropped counts

### Requirement: Digest gap counts are upper bounds
The agent SHALL report `GAP` counts according to `MEDIA_DIGEST_ENTRY_KIND_GAP` in the [add-on protobuf contract](../../../proto/agent/addon/v1/addon.proto).

#### Scenario: Ack lost on disconnect
- **WHEN** an add-on receives a frame, the call ends before its ack reaches the agent, and the feed reconnects under the same subscription
- **THEN** the next feed call starts with `GAP` entries that count that frame's entries, even though the add-on received them

### Requirement: Record relay capability
When the assignment's capabilities include `record-relay:v1` and the running add-on advertises it, the agent SHALL pull frames through `RelayRecords` from the add-on's durable spool. It SHALL append them to the edge spool as `serviceradar.addon.record` v1 records carrying opaque payloads of at most 256 KiB, and acknowledge cumulatively only after appending. Core SHALL publish each record's payload unmodified to `addons.records.<addon_id>.v1`, in the core-owned `ADDON_RECORDS` stream, with `Nats-Msg-Id` `<addon_id>:<agent_id>:<instance>:<seq>`.

#### Scenario: Uplink outage
- **WHEN** the agent's uplink is down for 2 hours while an add-on produces records
- **THEN** the records remain in the add-on spool or the agent edge spool, and every record is published once the uplink returns, each carrying its `seq` so consumers can restore per-instance order and discard duplicates

#### Scenario: Payload passthrough
- **WHEN** a record is published
- **THEN** its payload bytes on `addons.records.<addon_id>.v1` are identical to the bytes the add-on produced

### Requirement: Declared device access for add-ons
An add-on manifest MAY declare host access paths from an allowlist. The agent SHALL grant only declared, allowlisted access to a systemd-supervised add-on. Device nodes use `DeviceAllow=` and any required supplementary groups. The PC/SC socket uses the host's PC/SC access controls, with a supplementary group when present. The agent MUST refuse to activate an add-on that declares a path outside the allowlist.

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

### Requirement: Record return capability
For add-ons that advertise `record-return:v1`, core SHALL deliver each message published on `addons.returns.<addon_id>.v1` in the core-owned `ADDON_RETURNS` stream to the single add-on instance named by its `Sr-Agent-Id` and `Sr-Addon-Instance` headers, the same headers core sets on that add-on's records. The agent SHALL hand the payload to that instance unmodified over `StreamRecordReturns`, and core SHALL acknowledge the stream message only after the add-on acknowledges it. A return payload MUST be at most 64 KiB.

#### Scenario: Addressed return
- **WHEN** a consumer publishes a return addressed to instance `i1` of add-on `a`
- **THEN** only instance `i1` of add-on `a` receives it, with payload bytes identical to those published

#### Scenario: Agent offline
- **WHEN** the addressed agent is disconnected while returns are published for one of its instances
- **THEN** the returns are delivered in publish order after the agent reconnects, as long as they are within the stream's retention

#### Scenario: Redelivery after restart
- **WHEN** the agent restarts after handing a return to the add-on but before the add-on acks it
- **THEN** the return is delivered again with the same `return_id`

#### Scenario: Core restarts with returns waiting
- **WHEN** core restarts while returns wait for an offline instance and newer returns for it are published
- **THEN** the instance receives the retained returns in publish order once its agent reconnects

### Requirement: Waiting returns are not evicted
When `ADDON_RETURNS` reaches its byte limit, it SHALL refuse new returns so that their publisher sees the failure. The stream MUST NOT evict an existing return to admit a new one. A return SHALL leave the stream when its add-on acknowledges it.

#### Scenario: Full stream
- **WHEN** returns waiting for an offline agent fill the stream and a consumer publishes another
- **THEN** the publish is refused, and the waiting returns are delivered if the agent reconnects before they expire

### Requirement: Unaddressed and oversized returns are refused
Core MUST NOT deliver a return that lacks agent ID and instance headers, names an instance not assigned that add-on, or exceeds 64 KiB. It SHALL terminate such messages and count the refusal.

#### Scenario: Missing instance header
- **WHEN** a return is published without an instance header
- **THEN** no add-on instance receives it, and the refusal counter increases

### Requirement: Return delivery is isolated from relaying
A slow or stalled return consumer in an add-on MUST NOT delay record relay or the media digest feed. The agent SHALL bound unacked returns per add-on instance and stop pulling returns from core while the bound is reached.

#### Scenario: Stalled add-on
- **WHEN** an add-on stops acknowledging returns while it is relaying records
- **THEN** its records keep relaying, and returns wait in `ADDON_RETURNS`

#### Scenario: Backlog for an offline agent
- **WHEN** hundreds of returns wait for an offline agent and a return is published for an instance on a connected agent
- **THEN** the connected instance receives its return without waiting for the offline one

### Requirement: Return publishers are explicit
The chart SHALL require each `addonRecords.consumers` entry to name an mTLS client identity, render a static NATS user for it, and grant publish on `addons.returns.<addon_id>.v1` for that entry's add-on IDs only when the entry sets `returns: true`. Without such an entry, the chart MUST grant no external consumer permission to publish under `addons.returns.>`.

#### Scenario: Default chart
- **WHEN** the chart is rendered without consumer entries that set `returns: true`
- **THEN** the static user permissions test confirms that no external identity can publish under `addons.returns.>`

#### Scenario: Consumer with returns
- **WHEN** an entry names identity `example-consumer` for add-on `a` with `returns: true`
- **THEN** `example-consumer` can consume `addons.records.a.v1` and publish `addons.returns.a.v1`, and nothing else under `addons.returns.>`


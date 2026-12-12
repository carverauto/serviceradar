## ADDED Requirements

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

### Requirement: Return publishers are explicit
The chart SHALL require each `addonRecords.consumers` entry to name an mTLS client identity, render a static NATS user for it, and grant publish on `addons.returns.<addon_id>.v1` for that entry's add-on IDs only when the entry sets `returns: true`. Without such an entry, the chart MUST grant no external consumer permission to publish under `addons.returns.>`.

#### Scenario: Default chart
- **WHEN** the chart is rendered without consumer entries that set `returns: true`
- **THEN** the static user permissions test confirms that no external identity can publish under `addons.returns.>`

#### Scenario: Consumer with returns
- **WHEN** an entry names identity `example-consumer` for add-on `a` with `returns: true`
- **THEN** `example-consumer` can consume `addons.records.a.v1` and publish `addons.returns.a.v1`, and nothing else under `addons.returns.>`

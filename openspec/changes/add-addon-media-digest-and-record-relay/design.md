# Design: media digest feed, record relay, and device access for native add-ons

## Decisions

### D1. Digests are computed in the shared relay uploader
Both native readers and Wasm streaming plugins go through the shared uploader, so it sees every
relayed access unit. Hashing happens there, inline:
1. Split the Annex B or length-prefixed payload into NAL units.
2. Keep the VCL NAL units: H.264 types 1-5, and H.265 types 0-31.
3. Hash each kept unit's bytes as received, including emulation-prevention bytes, but without
   start codes or length prefixes, in order:
   `digest = SHA-256("sr-au-v1" || codec || n || len_1 || nal_1 || ...)`.

Parameter sets, SEI, AUD and filler are excluded, because recorders may rewrite them. The cost
is a SHA-256 pass over payload slices, with no copies. Golden vectors (H.264 and H.265, Annex B
and AVCC, B-frames) live in `go/pkg/agent/testdata/media_digest/`.

### D2. Feed semantics
`StreamMediaDigests(stream MediaDigestFrame) returns (stream MediaDigestAck)`. The agent is the
client and the producer, as with `StreamMetricFeed`.
- **Frames.** Each frame batches entries defined in the
  [add-on protobuf contract](../../../proto/agent/addon/v1/addon.proto).
- **Flow control.** The agent bounds the unacked frames per add-on. On overflow it drops entries
  and sends a `gap` entry with the count per stream instead. It never blocks or slows the relay.
- **Session events.** Relay session start and stop are sent as entries too, so a consumer can
  tell a stream ending from a stream being lost.

### D3. Record relay semantics
`RelayRecords(stream RecordRelayAck) returns (stream AddonRecordFrame)`, shaped like `RelayOtlp`.
- **Durability.** The add-on owns a durable spool. The agent appends frames to its edge spool as
  `serviceradar.addon.record` v1 records, and acks cumulatively only after appending.
- **Size.** A record is at most 256 KiB.
- **Wire shape.** An `AddonRecordFrame` is a `seq` (non-zero, persistent and monotonic per
  instance) and the opaque `payload` (non-empty). `seq` must strictly increase within one call.
  `RecordRelayAck.acked_seq` acknowledges cumulatively. Both SDK server adapters end the stream
  with `INVALID_ARGUMENT` on a frame with a zero seq, an empty or oversized payload, or a seq not
  greater than the previous frame's in the same call, so it never reaches the agent. Keeping seq
  persistent and monotonic across calls is the add-on spool's job.
- **Grant.** A standing grant for the `serviceradar.addon.record` package controls access.
- **Projection.** Core's projector publishes the payload bytes unmodified to
  `addons.records.<addon_id>.v1`. It adds headers for agent ID, add-on ID, add-on version and
  instance. The [record relay requirement](specs/native-addon-data-capabilities/spec.md#requirement-record-relay-capability)
  defines the publication key. Sidecars can share an assignment ID across agents, so the key
  includes the agent ID to keep JetStream from deduplicating distinct records with the same seq.
- **Stream.** `ADDON_RECORDS` is core-owned, with file storage, a 7-day default `max_age`, and a
  finite `max_bytes` counted in the render-time budget.

**Implementation details (core side).** Where this design was silent:
- **Contract.** The catalog entry is `serviceradar.addon.record` v1 under the
  `serviceradar.agent.addon_record` package, a standing grant with one projected row per record
  and up to 512 KiB of projected write bytes, so every agent holds it with no migration.
- **What core refuses.** The projector (`ServiceRadar.Edge.Projectors.AddonRecord`) refuses a
  record whose `addon_id`, `addon_version` or `instance` breaks the edge payload's token rules,
  whose `seq` is zero, whose payload is empty or over 256 KiB, or that projects anything other
  than one row whose write bytes equal the edge record's uncompressed size: the whole encoded
  `AddonRecordV1` (identity, `seq` and payload with their protobuf framing), not the payload
  alone. The agent never produces these, so a refusal
  means a producer is not following the contract.
- **Publish before commit.** The projector publishes before the edge-record ledger commits and
  waits for the JetStream acknowledgement from `ADDON_RECORDS` (the publish carries
  `Nats-Expected-Stream: ADDON_RECORDS`). An unacknowledged publish, or one acknowledged by any
  other stream, fails the ingest and nothing is committed. A missing stream or a publish timeout
  redelivers the edge record until the edge-record retry budget is spent, then dead-letters it;
  a publish the broker denies (core lacks permission on the subject) is terminal and is
  dead-lettered on its first delivery. Either way the record is kept with its bytes intact and
  published by an operator redrive (`docs/edge-record-dead-letter-runbook.md`) once the stream
  accepts it. A record the ledger already holds is a replay and is not published again. The
  grant is checked before the publish and again inside the ledger transaction. A record whose
  grant is revoked before core publishes it is refused and not published; a revocation that
  lands while a publish is in flight can leave that one record on the stream while core reports
  it refused and does not commit it.
- **Duplicates.** A publish acknowledged before the ledger commit failed is republished on
  redelivery with the same `Nats-Msg-Id`. JetStream discards it inside the stream's duplicate
  window (its default); outside that window a consumer sees the record twice and discards the
  copy by `Sr-Agent-Id`, `Sr-Addon-Instance` and the `seq` in `Nats-Msg-Id`.
- **Order.** Core does not guarantee publication order. EventWriter workers across core replicas,
  and redelivery after a failed publish, can publish a later record of an instance before an
  earlier one; enforcing per-instance order would need sequencing state in core. Consumers
  restore order per (`Sr-Agent-Id`, `Sr-Addon-Instance`) by the `seq` in `Nats-Msg-Id`.
- **Stream ownership.** Core's EventWriter coordinator ensures `ADDON_RECORDS` at boot
  (`ServiceRadar.Edge.AddonRecordsStream`): limits retention, file storage, discard-old,
  subjects `addons.records.>`, `max_age` 7 days, and `max_bytes` and replicas from the chart
  (`core.eventWriter.streams.addon_records`). It creates the stream with one replica on a
  single-server NATS, and reconciles size, age and discard-old on an existing stream without
  lowering its replica count. It refuses, without changing it, a stream of that name whose
  subjects are not exactly `addons.records.>` or whose storage or retention (both immutable)
  differ. Until the stream exists a publish finds no stream and fails, and the record is
  redelivered and, past the retry budget, dead-lettered as above. Known limitation: a stream
  of that name the coordinator reports as a conflict still exists, and core publishes into it
  (the publish checks only the stream's name, not its configuration). The operator must remove
  or correct it.
- **Full stream.** Discard-old means a full stream drops its oldest records, like any other
  limits stream; the alternative, discard-new, would refuse publishes and stall delivery of
  every agent's edge records behind one slow consumer. `max_age` and `max_bytes` are therefore
  the consumer's catch-up window, sized per profile in `helm/serviceradar/files/jetstream-profiles.yaml`
  (4 MiB to 1 GiB at R3). Small, medium and tenant-2g take it from their primary edge-record
  reservation to stay inside their budgets. On upgrade, core keeps that discard-new stream's old
  `max_bytes` until it stores strictly less than the new cap, so until the smaller cap applies the new
  reservation is additional; the profile runbook has the operator's before-and-after check. The chart budgets the stream at no fewer than the
  profile's replicas even when fewer are requested, because core never lowers an existing
  stream's replicas.
- **ACL.** Core's static NATS user may publish `addons.records.>`.

### D4. Device access
An add-on manifest field, `devices`, lists required device nodes. The agent checks each against
an allowlist: `/dev/tpmrm0` and the PC/SC socket to start. For systemd-supervised add-ons, the
agent renders `DeviceAllow=` and supplementary groups (`tss`, plus the PC/SC group). An add-on
that declares any other device is refused activation. An add-on that declares nothing gets no
devices.

### D5. Consumers
`addonRecords.consumers` in chart values maps NATS identities to the add-on IDs whose subjects
they may consume. The chart renders consumer-create grants on `ADDON_RECORDS`, filtered to those
subjects. The guard below describes the default grants.

**Implementation details.** Where this design was silent
(`helm/serviceradar/templates/_nats_addon_records.tpl`):
- **Identity.** The chart defines no operator NATS users, so every entry names an `identity`: a
  client certificate CN of at most 64 lowercase letters, digits and hyphens. The chart renders its
  static user with the subject template of its own identities. See the
  [data pipeline guide](../../../docs/docs/data-pipeline.md) for certificate setup and accepted
  values. The name bounds keep every rendered subject within core's 512-byte subject limit.
- **One consumer per add-on.** For each add-on ID an entry may create, inspect, pull from, ack and
  delete one pull consumer named `<identity>_<addon_id>`, created by stream name through the
  filtered `CONSUMER.CREATE` API subject so the broker binds the filter, then bound with consumer
  info. It holds no account or stream info grant. Identities hold no underscore, so no entry can
  name, and pull from, another entry's consumer. The legacy durable-create subject carries no
  filter and is not granted. Replies use the entry's own inbox prefix, `_INBOX.<identity>`.
- **The guard.** It keeps built-in chart identities from operating on `ADDON_RECORDS` and
  `ADDON_RETURNS` through the JetStream API (creating, deleting, pulling from or acking consumers,
  purging, reading stored messages, managing either stream) and from publishing
  `addons.returns.>`. The denies cover each API shape that addresses one of the two streams: stream
  operations with one- and two-token names, consumer operations with one- and two-token names
  (`*` and `*.*` before the stream, so `MSG.NEXT`, `DURABLE.CREATE`, `LEADER.STEPDOWN`,
  `PEER.REMOVE`, `PEER.EVACUATE` and any later two-token operation), direct gets, and both
  acknowledgement formats (`$JS.ACK.<stream>.>` and the domain- and account-qualified
  `$JS.ACK.*.*.<stream>.>`). An entry is granted both formats for its own consumer. A built-in
  identity is guarded only when one of its publish allow patterns, literal or wildcard,
  intersects one of those denies (NATS subject intersection); the others keep their permissions
  unchanged. The intersection is syntactic, so the log collector's
  `CONSUMER.CREATE.<rule bucket stream>.>` grant and the media worker's own-consumer ack grant
  are guarded too; neither loses an operation it performs. Core, the operator tools pod and the legacy
  organization-wide `O=ServiceRadar` certificate stay unrestricted, as they are for every subject.
  These guarantees cover the chart's static users only.
- **Known limitations.**
  - The guard does not hide records from ServiceRadar's own services that already observe broad
    subject spaces: the gateway's `>` subscription and `_INBOX.>` subscribers can observe record
    publications and pull deliveries, and a built-in with stream-management rights could define
    another stream sourcing these streams. Those are ServiceRadar's own components, and edge leaf
    credentials hold the same breadth.
  - The broker cannot restrict the body of a consumer-create request, so an entry could create a
    push consumer that delivers its own add-ons' records to another subject. It gains no records it
    may not already read.
  - With `nats.certificateAuthorization` on, removing an entry does not revoke a certificate core
    has already adopted with that entry's permissions; the operator must also revoke the adopted
    certificate.
- **Edge leaf credentials.** Leaf-server credentials and leaf default permissions, which core
  mints, grant `$JS.API.>` on every stream. Narrowing them is outside the chart's static users and
  this change.

## Risks / Trade-offs

- **Normalization mismatch with recorders.** Golden vectors pin the agent's behavior, and
  consumers validate the recorded media against them.
- **Device access widens the add-on surface.** This is limited to an allowlist and to explicit
  manifest declarations. Add-on artifacts are already signed, so the declarations can be audited.

# Design: record returns and consumer identities for native add-ons

## Decisions

### D1. Returns are addressed to one instance
Records reach NATS with headers naming the agent, the add-on, its version and the instance
(`add-addon-media-digest-and-record-relay` D3). This change pins the two addressing header
names, for records and returns alike: `Sr-Agent-Id` (the name core's other projectors already
use) and `Sr-Addon-Instance`. A return MUST carry the `Sr-Agent-Id` and `Sr-Addon-Instance`
values of the record it answers. Core refuses returns that lack them, or that name an
instance that isn't assigned that add-on: it terminates the message and counts it. There is no
broadcast, so a return never reaches an instance it wasn't meant for.

The instance is the add-on assignment ID the agent received with the add-on (the add-on ID when
the assignment has none). The instance is unique only within one agent, which is why records
and returns always pair it with `Sr-Agent-Id`. An agent runs at most one instance per assignment,
so the pair of agent ID and instance names exactly one running add-on.

### D2. Transport
- **Stream.** `ADDON_RETURNS` is core-owned, file-backed, subjects `addons.returns.*.v1`, with a
  24-hour default `max_age` and a finite `max_bytes` counted in the render-time budget. It is a
  work queue with the discard-new policy. See the
  [JetStream profile runbook](../../../../docs/nats-jetstream-profile-runbook.md#what-the-chart-enforces)
  for capacity and upgrade guidance.
  `Nats-Msg-Id` set by the publisher deduplicates within the stream window.
- **Core to agent.** Core consumes `ADDON_RETURNS` and sends each return to the addressed agent
  as a control-channel message. It acks the stream message only after the agent confirms
  delivery to the add-on. If the agent is offline, the return waits in the stream until the
  agent reconnects or `max_age` expires.
- **Agent to add-on.** The agent is the client and the producer, as with `StreamMetricFeed`, so
  frames travel on the request stream. The
  [add-on protobuf contract](../../../../proto/agent/addon/v1/addon.proto) defines the
  `StreamRecordReturns` frames and acknowledgements.
- **Bounds.** A return payload is at most 64 KiB. The agent keeps at most a fixed number of
  unacked returns per add-on instance; past that it stops pulling from core, which leaves the
  backlog in the stream. Returns never share a queue with relayed records or media digests, so a
  slow return consumer can't delay either.

### D3. Ordering and duplicates
Returns for one instance are delivered in stream order. Delivery is at least once: an add-on
MUST tolerate a repeated `return_id`, for example after an agent restart between delivery and
ack.

### D4. Consumer identities and grants
An `addonRecords.consumers` entry gains:
- `identity`: an mTLS client certificate CN. The chart renders a static NATS user for it,
  verified by the existing NATS TLS configuration.
- `returns`: when `true`, the identity may publish on `addons.returns.<addon_id>.v1` for each
  add-on ID in its entry, and nowhere else under `addons.returns.>`.

Every entry needs its own `identity`; an entry without one fails the render.

**Implementation note.** The chart defines no operator NATS users, so there is no existing user an
entry could extend: every entry names an `identity` (see `add-addon-media-digest-and-record-relay`
D5 for the rendered grants). `returns` must be a boolean; only an entry with `returns: true` may
publish under `addons.returns.>`, and only its own add-ons' subjects. Among the chart's static
users, every built-in identity that could reach those subjects is denied them, except core, the
operator tools pod and the legacy organization-wide `O=ServiceRadar` certificate, which stay
unrestricted as they are for every subject. Edge leaf credentials are outside this boundary.

## Risks / Trade-offs

- **A consumer can address any instance of its add-on.** The grant is scoped per add-on ID, not
  per instance. Instances are expected to authenticate the payloads they act on, as they already
  do for any input they trust.
- **Return latency depends on the control channel.** Returns are meant for acknowledgements and
  small exchanges, not bulk data; the 64 KiB cap reflects that.

### D5. Delivery and resource limits

The coordinator pulls up to 256 messages per request and holds at most 20,000
unconfirmed messages across all instances. The window is wide so that returns
waiting for offline agents do not stop delivery to the others; only a full
window pauses new pulls across instances. Every held message is still in the
stream, so the stream's byte limit also bounds the memory they use. The
coordinator processes one head per instance and sends progress acknowledgments
while waiting. Offline heads and agent refusals retry every five seconds until
expiry. Stream age and byte limits bound retention even during an outage.

The coordinator recreates its durable consumer each time it connects. The work
queue keeps every unconfirmed return, so the new consumer delivers them in
stream order. A kept consumer would hand out newer returns before the ones its
previous owner left unconfirmed, which breaks the order D3 promises.

Core pulls into `_INBOX.addon_returns.<uuid>`. JetStream can carry the stored
return subject on the wire, so the chart's subscription guard covers both
subject spaces. See the [data pipeline guide](../../../../docs/docs/data-pipeline.md#native-add-on-record-relay)
for the static-user grants.

The publisher supplies a stable `Nats-Msg-Id` as the return ID. Core sends
`addon.record_return` with base64 payload bytes only on the live control
channel. The command audit row contains routing metadata. Only successful
command completion acknowledges JetStream. The agent requires explicit
approval and advertisement of both relay and return capabilities, and waits
up to eight seconds for the matching ID before releasing its slot.

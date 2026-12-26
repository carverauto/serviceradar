# Design: durable delivery from edge leaves

## Context

Collectors on a leaf create their streams on the leaf: `events` (syslog, traps,
OTLP), `flows` and `ARANCINI_CAUSAL` (BMP). The leaf's JetStream has its own
domain. A managed leaf uses `edge_<site id without dashes>`; every downloaded
bundle uses the literal `edge`.

EventWriter already works in the shape this change needs. One coordinator
(`ConsumerReconciler`) creates durable pull consumers, every core replica binds
them, and a message is acknowledged after its rows are stored.
`JetstreamConsumer` already accepts a JetStream domain.

The only hub that accepts leaves today is a Helm install with both
`nats.leafnodes` and `nats.certificateAuthorization` enabled. Compose and
packaged hubs have no leaf listener.

## Goals / Non-Goals

Goals:

- Every telemetry message a leaf stored reaches ServiceRadar once the leaf
  reconnects, unless the leaf's own limits deleted it first.
- A deletion on the leaf before the message was read is counted and shown.
- No message creates a second row because of an outage, a restart or a
  redelivery.
- Nothing for an operator to configure.

Non-Goals:

- Signals that no leaf stream stores: MQTT camera events and Falco alerts sent
  through a leaf. They keep crossing live and are still lost during an outage.
  Task 7.4 files the issue for them.
- A leaf listener for Compose and packaged hubs.
- Edge records. Their guarantee runs from the agent's spool to the hub.
- Surviving loss of the leaf's disk.

## Decisions

### D1: Read the leaf's stream; do not copy it

Core creates durable pull consumers on the leaf through
`$JS.<domain>.API.CONSUMER.CREATE`. EventWriter pulls through
`$JS.<domain>.API.CONSUMER.MSG.NEXT` and acknowledges a message after its rows
are stored. The read position lives on the leaf, beside the messages it
describes.

The options were run on real brokers: a 2.14.0 hub with no JetStream domain and
narrow leaf grants, as in Helm. The leaf ran 2.12.6 (the packaged version), and
the direct-read cases other than link delay were repeated with a 2.14.0 leaf.

| Case | Direct read |
|---|---|
| Leaf cut off, hub killed meanwhile, then reconnected | every message, none repeated |
| Hub killed 3 times and leaf twice under load | every message; under 1% redelivered |
| Store down while 20 MB arrived | the backlog stayed on the leaf, then drained |
| Leaf store replaced | durable created again; every new message read |
| 25 ms and 50 ms delay each way | about 58,000 and 36,000 messages/s of 1 KiB |

Alternatives considered:

- **A hub mirror per leaf stream.** Rejected. A mirror that reaches its size limit
  stops copying and does not resume when space is freed; it took a hub restart.
  A long store outage would cause exactly that. After the leaf's store is
  replaced, a mirror also skips new messages until their numbers pass the old
  ones, while reporting a lag of 0.
- **One hub stream with a source per leaf.** Rejected. When a leaf's copied
  messages had left the hub stream and the hub restarted, that leaf's backlog was
  skipped without an error (2.12.8). A fixed start position avoids the loss but
  copies the whole leaf stream again.
- **One hub stream per leaf with a single source.** It resumes after filling up.
  Rejected because an empty stream does not hold a reliable read position, and
  each leaf would need its own reserved hub storage.
- **Make collectors wait for the hub's acknowledgement.** Rejected. Every
  collector would need its own disk queue, which the leaf already is.

Cost of the choice: a backlog stays on the leaf until EventWriter has stored it,
so a site that loses its leaf's disk soon after an outage loses what had not been
read yet.

### D2: One set of durables per leaf, with names unique in the deployment

For each leaf stream, core creates one durable per EventWriter entry that reads
that stream on the hub, with the same filter subject. The messages then use the
existing pipelines and processors, and one slow signal does not hold up another.

A durable is named `<EventWriter durable>_<domain>`. The name must be unique
across the hub and every leaf, because an acknowledgement goes to
`$JS.ACK.<stream>.<durable>...`, which does not name the domain. With equal names,
an acknowledgement for one leaf could reach another leaf and mark an unread
message as read.

`Producer` finds the configured entry from the acknowledgement's stream name
today. Hub and leaf streams share names, so it uses the pull inbox instead.

### D3: Telemetry has one path

For a leaf that is read directly, its hub grant no longer lets it publish or
receive telemetry subjects. The leaf's own stream is then the only stream that
stores and acknowledges a collector's message.

Only the hub enforces this. The leaf's configuration does not change, so
installed leaves need no visit and a modified leaf cannot opt out.

### D4: The leaf's grant is an exact list

Publish (leaf to hub):

- `sr.leafread.<domain>.>`: replies and pulled messages, on EventWriter's inboxes;
- subjects no leaf stream stores, only for a site that uses them, such as
  `mqtt.events.<vendor>.<site>.>`.

Subscribe (hub to leaf):

- `$JS.<domain>.API.STREAM.INFO.*` and `$JS.<domain>.API.CONSUMER.>`;
- `$JS.ACK.<stream>.<durable>.>` for each of its own durables.

The existing denies stay. In the tests this list was enough for every case above.
A client on the leaf could not add to a hub stream, acknowledge a hub consumer's
message, delete another leaf's stream, or insert a message into another leaf's
reader.

Task 1.1 lists everything that crosses the connection today before `>` is
removed. The trap change later adds only that site's trap subjects.

Core's own grant gains `$JS.*.API.STREAM.INFO.*`, `$JS.*.API.CONSUMER.>` and a
subscription to `sr.leafread.>`, in the chart, Compose and packages.

### D5: What a leaf sends is not trusted

- The reader acknowledges only a reply subject that starts with
  `$JS.ACK.<stream>.<its own durable>.`. Otherwise a modified leaf could make core
  publish to a subject of the leaf's choosing.
- The reader drops and counts a message whose subject does not match its entry's
  filter.
- A leaf stays trusted for the content of its own site's telemetry, as today.

### D6: Row identity includes the leaf and its store

A message without `Nats-Msg-Id` gets its row id from the stream name and sequence.
Every leaf has an `events` stream that starts at 1, so for a leaf the identity is
the domain, the stream's creation time, its name and the sequence. Without this,
messages from two sites would get the same id and one would be dropped as a
duplicate. The creation time keeps ids distinct after a leaf's store is replaced.

The BMP projector orders router state by stream sequence. It compares sequences
only within one source (domain and creation time), and a change of source starts
a new order.

### D7: Leaf streams have a size and keep messages long enough

| Stream | Size | Age limit |
|---|---|---|
| `events` | 4 GiB | 7 days |
| `flows` | 3 GiB | 7 days |
| `ARANCINI_CAUSAL` | 2 GiB | 24 hours, as today |

They fit the leaf's default 10 GB store together. The values are stored with the
edge site, with these defaults in code. The collector bundle carries them, because
each collector sets the limits of its own stream when it starts. `events` gets the
same limits whichever collector creates it; today it is unlimited without the OTel
collector.

`ARANCINI_CAUSAL` refuses new messages when it is full, and messages that were
already read still take up space, so a longer age limit would make it refuse
sooner.

The new limits reach an installed collector when its configuration is next
installed. Until then its present limits apply, and the site page shows them.

### D8: Switching an installed leaf

Core switches one leaf at a time, without operator action:

1. The leaf is managed, has its own domain and answers `STREAM.INFO`.
2. Core creates the durables, starting at the first message the leaf still holds.
3. Core changes the leaf's grant and disconnects it, as it does for any changed
   grant. The leaf reconnects by itself.
4. When the leaf is back under the new grant, core records it as switched and
   EventWriter starts reading.

A failure before step 3 leaves the leaf as it was. A failure in step 3 or 4 is
retried; meanwhile the leaf stores everything.

Messages that crossed live before the switch are read again once. Syslog and flow
messages carry a message ID or a content-based key, so they map to the rows they
already have. OTLP logs and traps have neither, so those still on the leaf are
stored a second time, once. Task 4.3 checks what BMP events do. Starting later
would avoid repeats but could skip an earlier outage's messages, which is the loss
this change exists to end.

The switch has no off setting. Two delivery paths would each need tests and
support.

### D9: Lifecycle

- **Enrolled:** core creates the durables once the leaf answers. A collector added
  later is picked up when its stream appears.
- **Unreachable:** retried with backoff, per leaf. It never delays another leaf or
  the hub's own streams.
- **Durable or store missing:** core creates the durables again from the first
  message.
- **Revoked:** reading stops, since the connection is refused. The page says how
  many messages were waiting when the leaf was last seen, before the operator
  confirms.
- **Re-enrolled at the same site:** same domain, so reading continues.

### D10: What operators see

Core reads each leaf's stream and durable state every minute. The edge site page
shows one of: reading, catching up (with the number waiting), unreachable since a
time, or not durable (with the reason and what to do). It also shows the time of
the last message read and the number that expired unread, which is the leaf
stream's first sequence compared with the durable's acknowledged position.

One event is raised when a leaf has been unreachable for 15 minutes (a stored
setting) and one when messages expired unread.

### D11: Unmanaged leaves

A downloaded bundle uses the site's own domain instead of `edge`. In a test, a
leaf restarted under a new domain kept its stored messages.

A leaf that still uses `edge` cannot be told apart from another one, so it is not
switched. It keeps today's behaviour, and its site shows "not durable" with the
instruction to install the current bundle.

### D12: Built in EventWriter now, carried into the Rust writer

Messages are being lost today, and the Rust writer is a large change that ships in
one switch. The grants, domains, durables, status and leaf limits live in core and
stay. Only the reading side in `Producer` is replaced. The writer gets the leaf
entries from core and needs the gate cases of task 6.

## Risks / Trade-offs

- **Many leaves mean many small pulls:** about ten durables per leaf, per replica.
  Task 6.5 measures 200 leaves before release. Long-poll pulls keep an idle leaf
  nearly free.
- **A backlog arrives late.** Rows keep their own timestamps, but an alert based on
  an old log can fire after the reconnect. That is correct and may surprise.
- **Removing `>` could cut a use nobody listed.** Task 1.1 is the inventory. The
  hub's NATS log records refused subjects, but core does not see them, so the
  inventory and the test of task 3.3 have to catch this before release.
- **Order within a batch can change on redelivery,** as with the hub's streams.

## Open Questions

1. Is 7 days the right default for how long a site may be offline, given the 10 GB
   leaf store? A busy site reaches the size limit first.

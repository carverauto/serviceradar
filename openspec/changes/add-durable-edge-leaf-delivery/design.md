# Design: durable delivery from edge leaves

## Context

Collectors on a leaf create their streams on the leaf: `events` (syslog, traps,
OTLP), `flows` and `ARANCINI_CAUSAL` (BMP). A managed leaf runs JetStream in the
local account `EDGE` with its own domain, `edge_<site id without dashes>`.

EventWriter acknowledges a message after its rows are stored, and its
processors are chosen by subject. Its hub pipelines other than flows pull with
`no_wait` every 100 ms and share one buffer and pull budget per pipeline.
`ARANCINI_CAUSAL` processors run only on the coordinator, under
`CoordinatorSupervisor`, because they need a single writer.

The only hub that supports managed leaves is a Helm install with both
`nats.leafnodes` and `nats.certificateAuthorization` enabled. The packaged
`nats-cloud.conf` template has a legacy leaf listener, which is out of scope.

## Goals / Non-Goals

Goals:

- Every telemetry message a managed leaf stored reaches ServiceRadar once the
  leaf reconnects, unless the leaf's own limits deleted it first.
- A deletion on the leaf before the message was read is counted and shown.
- No message creates a second row because of an outage, a restart or a
  redelivery.
- Nothing for an operator to configure.

Non-Goals:

- Unmanaged leaves. They are not switched, and their site is shown as not
  durable.
- Signals that no leaf stream stores: MQTT camera events and Falco alerts sent
  through a leaf. They keep crossing live and are still lost during an outage.
  Task 7.4 files the issue for them.
- Managed leaves on Compose or packaged hubs.
- Edge records. Their guarantee runs from the agent's spool to the hub.
- Surviving loss of the leaf's disk.

## Decisions

### D1: Read the leaf's stream; do not copy it

Core creates durable pull consumers on the leaf through
`$JS.<domain>.API.CONSUMER.CREATE`. EventWriter pulls through
`$JS.<domain>.API.CONSUMER.MSG.NEXT` and acknowledges a message after its rows
are stored. The read position lives on the leaf, beside the messages it
describes.

Core knows the leaf's stream names. It uses only `STREAM.INFO.<stream>`,
`CONSUMER.CREATE`, `CONSUMER.INFO` and `CONSUMER.MSG.NEXT`. It never looks a
leaf stream up by subject and never creates or updates a leaf stream, because
the collector owns it. The existing `JetstreamConsumer` discovery path is
therefore not used as it is.

Every request core sends to a leaf, including status checks, uses a reply inbox
under `sr.leafread.<domain>.`, never `_INBOX`, because the leaf's grant (D4)
allows no other reply subject.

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

With JetStream in a named leaf account `EDGE` with a domain, one unfiltered
durable delivered logs, OTLP logs and traces once each.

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

### D2: One durable per leaf stream, read by its own reader

Each leaf gets at most three durables, one per stream (`events`, `flows`,
`ARANCINI_CAUSAL`), with no filter subject. A durable is named
`sr_ew_<stream>_<domain>`. The name must be unique across the hub and every leaf,
because an acknowledgement subject does not always name the domain. With equal
names, an acknowledgement for one leaf could reach another leaf and mark an
unread message as read.

Each leaf stream has one reader in the deployment: a supervised process on the
coordinator, under `CoordinatorSupervisor`. One reader sees each stream in order,
which makes the loss count of D10 possible; the BMP processors need one writer
anyway; and idle pulls do not multiply with replicas. After a coordinator change,
the next coordinator continues from the leaf's durable.

The reader has its own pull budget, uses long-poll pulls (D1 inboxes) and holds a
bounded number of messages. It is not a Broadway pipeline and does not push into
one. It groups messages by subject with the existing routing and runs the
existing processor modules through `BatchRun` and `RetryLimit` itself. So a leaf
never uses the hub pipelines' shared buffer or pull budget, and never uses
another leaf's. The hub's `no_wait` pulls every 100 ms from one shared budget
would not survive many leaves. An unreachable leaf holds no budget and is retried
with backoff.

The reader also owns its durable. It starts, and starts again after any
missing-durable or missing-stream error, in this order: create the durable
(creating an existing one with the same configuration changes nothing), read
`STREAM.INFO`, store the stream's creation time and starting `last` (D10) in the
registry if the creation time is new or the leaf has not reached step 3 of D8,
and only then pull. A replaced store
removes the durable, so pulls fail and the reader goes through this order again
before it reads a message of the new stream. One process thus owns a leaf
stream's durable, creation time, `last` and loss total.

Trade-off: one core node carries all leaf traffic. Task 6.5 records the highest
rate one coordinator sustains. Spreading leaves over several nodes is left to the
Rust writer; until then a leaf holds what has not been read.

The reader accepts only the subjects that managed collectors store in that
stream. It acknowledges, drops and counts any other subject.

Trade-off: the signals of one leaf in one stream share one in-flight allowance,
so a processor that keeps failing can hold up that leaf's other signals in the
same stream. One durable per signal was rejected because it multiplies idle pulls
and cannot count expired messages exactly.

### D3: Telemetry has one path

For a leaf that is read directly, its hub grant no longer lets it publish or
receive telemetry subjects. The leaf's own stream is then the only stream that
stores and acknowledges a collector's message.

Only the hub enforces this. The leaf's configuration does not change, so
installed leaves need no visit and a modified leaf cannot opt out.

### D4: The leaf's grant is an exact list

Publish (leaf to hub):

- `sr.leafread.<domain>.>`: replies to every request core sends (D1) and pulled
  messages;
- subjects no leaf stream stores, only for a site that uses them, such as
  `mqtt.events.<vendor>.<site>.>`.

Subscribe (hub to leaf):

- `$JS.<domain>.API.STREAM.INFO.*` and `$JS.<domain>.API.CONSUMER.>`;
- both acknowledgement forms for each of its own durables:
  `$JS.ACK.<stream>.<durable>.>` and `$JS.ACK.<domain>.*.<stream>.<durable>.>`.
  The tests saw the first form.

The existing denies stay. In the tests this list was enough for every case above.
A client on the leaf could not add to a hub stream, acknowledge a hub consumer's
message, delete another leaf's stream, or insert a message into another leaf's
reader.

Task 1.1 lists everything that crosses the connection today before `>` is
removed. Later changes add to the list: the trap change adds only that site's
trap subjects, and `refactor-collectors-onto-shared-ingest-pipeline` task 2.3
adds read access to the rule bucket in the hub's JetStream domain when it ships.
That change also gives the Helm hub a JetStream domain, which does not affect
reading leaves.

This change owns the leaf's hub grant; `add-token-edge-leaf-onboarding` refers to
it.

Core's own grant gains `$JS.*.API.STREAM.INFO.*`, `$JS.*.API.CONSUMER.>` and a
subscription to `sr.leafread.>`, in the Helm chart only.

### D5: What a leaf sends is not trusted

- A message whose reply subject is not one of the two forms of D4 for the
  reader's own stream and durable is refused: not stored, nothing published to
  its reply subject, and counted. Otherwise a modified leaf could make core
  publish to a subject of the leaf's choosing.
- The reader drops and counts a message whose subject is not one its stream's
  managed collectors store (D2).
- A leaf stays trusted for the content of its own site's telemetry, as today.

### D6: Message identity includes the leaf and its store

A message without `Nats-Msg-Id` gets its row id from the stream name and sequence.
Every leaf has an `events` stream that starts at 1, so for a leaf the identity is
the domain, the stream's creation time, its name and the sequence. Without this,
messages from two sites would get the same id and one would be dropped as a
duplicate. The creation time keeps ids distinct after a leaf's store is replaced.

`RetryLimit` and its `FailureLog` count failed deliveries per stream and
sequence. They use the same source identity, so one leaf's failures never count
against another leaf's message or a hub message.

The BMP projector checks `last_stream_seq` on both `bmp_router_connections` and
`bmp_peer_sessions`. Both are scoped by source (domain and creation time), and
router connections also store the last event time. After a change of source, a
message older than the router's current state, compared by event time, does not
change router or peer state. Only `arancini.peers.>` and `arancini.updates.>`
messages create event rows.

### D7: Leaf streams keep messages long enough

Leaf streams keep the packaged sizes of `jetstream-sizes.env`. Only the age
changes:

| Stream | Size (packaged) | Age limit |
|---|---|---|
| `events` | 2 GiB | 7 days |
| `flows` | 3 GiB | 7 days |
| `ARANCINI_CAUSAL` | 2 GiB | 24 hours, as today |

Together the sizes use about 75% of the leaf's 10 GB store. Generated collector
configuration for an edge site sets both size and age for every collector, so a
collector on a host without the NATS package has them too. Where
`jetstream-sizes.env` is installed, it still overrides the size, with the same
values. flowgger and trapd, which today create `events` without limits and
never update them, set and reconcile a size or age limit on `events` only when that limit is
configured for them; without one they leave the stream's limits alone, as today.
`serviceradar-trapd.service` loads `jetstream-sizes.env` like the other
collectors. Hub deployments configure neither limit for trapd, so nothing changes
there.

The CLI's `mergeManagedConfiguration` keeps most installed values when a
configuration is installed again. It treats the stream size and age as owned
by the generated configuration for flow-collector, trapd and flowgger, so the
new values replace installed ones.

`ARANCINI_CAUSAL` refuses new messages when it is full, and messages that were
already read still take up space, so a longer age limit would make it refuse
sooner.

The new ages reach an installed collector when its configuration is next
installed. Until then its present limits apply, and the site page shows them.

### D8: Switching an installed leaf

Core switches one leaf at a time, without operator action:

1. The leaf is managed and answers `STREAM.INFO`.
2. The leaf's readers prepare as in D2, with durables starting at the first
   message the leaf still holds, and do not pull yet.
3. Core changes the leaf's grant and disconnects it, as it does for any changed
   grant. The leaf reconnects by itself.
4. When the leaf is back under the new grant, core records it as switched and
   the readers start pulling.

A failure before step 3 leaves the leaf as it was. A failure in step 3 or 4 is
retried; meanwhile the leaf stores everything.

Messages that crossed live before the switch are read again once. Syslog and flow
messages carry a message ID or a content-based key, and BMP event rows from
`arancini.peers.>` and `arancini.updates.>` already have a content-based
identity, so they map to the rows they already have. OTLP logs and traps have
neither, so those still on the leaf are stored a second time, once. Starting
later would avoid repeats but could skip an earlier outage's messages, which is
the loss this change exists to end.

The switch has no off setting. Two delivery paths would each need tests and
support.

### D9: Lifecycle

- **Enrolled:** the readers create the durables once the leaf answers. A collector added
  later is picked up when its stream appears.
- **Unreachable:** retried with backoff, per leaf. It never delays another leaf or
  the hub's own streams.
- **Durable or store missing:** the reader goes through its start order (D2)
  again.
- **Revoked:** reading stops, since the connection is refused. The page says how
  many messages were waiting when the leaf was last seen, before the operator
  confirms.
- **Re-enrolled at the same site:** same domain, so reading continues.

### D10: What operators see

Each leaf stream's reader checks its stream and durable state every minute. The
edge site page shows, beside the site's connected or disconnected status that
`add-token-edge-leaf-onboarding` owns, one of: reading, catching up (with the
number waiting), unreachable since a time, or not durable (with the reason and
what to do). It also shows the time of the last message read and the number that
expired unread.

To count expired messages, the leaf registry keeps per leaf stream its creation
time, `last` (the highest sequence received or already accounted for) and a
running total of lost messages. `last` only moves forward:

- When the reader receives sequence `s` above `last + 1`, it reads the stream's
  `first_seq` and adds `max(0, min(s, first_seq) - last - 1)`. Sequences still in
  the stream are not lost; they were delivered, dropped on the way, and will be
  redelivered. The reader stores the increase before it processes the message
  after the gap. After any sequence `s`, `last` becomes `max(last, s)`.
- The status check changes nothing unless it finds a loss. If
  `first_seq - 1 > max(last, delivered.stream_seq)`, it adds the difference and
  sets `last` to `first_seq - 1`. This finds a loss when everything expired and
  nothing new arrived. Otherwise `last` stays, and a message in flight reveals
  the gap.
- The stream's own reader performs the status check, so one process changes
  `last` and the total, and the two rules cannot count the same gap twice. It
  stores `last` and the total together in one update.
- `last` starts at `max(0, first_seq - 1)` when a leaf is first switched, so
  messages that aged out before the switch are not counted and an empty stream
  starts at 0. Until step 3 of D8 changes the leaf's grant, every preparation
  sets it again, because messages still cross live; from step 3 on it is kept.
  It starts at 0 for a stream created later (new creation time), and after a
  reader restart at the higher of the stored `last` and the durable's
  `delivered.stream_seq`.

In the tests (2.14.0 hub; leaf 2.12.6 without a hub domain and leaf 2.14.0 with
one), with this rule, 50 messages that expired unread were counted as 50 when a
new message was read before any status check, when nothing new arrived, and when
a status check ran while the message after the gap was delivered but not yet
processed; each loss was counted once. Zero was counted for 100 messages that
expired before the first switch, for a leaf switched while its stream was empty,
for read messages that expired, and for 50 messages delivered, dropped on the way
and overtaken by newer ones, which were all read.

Known limits: messages delivered but not stored before they expired are not
counted, and a core crash between receiving a message after a gap and storing the
count can miss that gap.

One event is raised when a leaf has been unreachable for 15 minutes and one when
messages expired unread.

### D11: Built in EventWriter now, carried into the Rust writer

Messages are being lost today, and the Rust writer is a large change that ships in
one switch. The grants, durables, status and leaf limits live in core and stay.
Only the leaf reader is replaced. The writer gets the leaf entries from core and
needs the gate cases of task 6.

## Risks / Trade-offs

- **One coordinator reads every leaf:** up to three readers per leaf. Task 6.5
  measures 200 leaves before release. Long-poll pulls keep an idle leaf nearly
  free.
- **A backlog arrives late.** Rows keep their own timestamps, but an alert based on
  an old log can fire after the reconnect. That is correct and may surprise.
- **Removing `>` could cut a use nobody listed.** Task 1.1 is the inventory. The
  hub's NATS log records refused subjects, but core does not see them, so the
  inventory and the test of task 3.3 have to catch this before release.
- **Order within a batch can change on redelivery,** as with the hub's streams.

## Open Questions

1. Is 7 days the right age for how long a site may be offline? A busy site
   reaches the packaged size limit first.

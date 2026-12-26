# Design: SNMP trap engine, MIB library and MIB browser

## Context

Traps take this path today: `trapd` parses one datagram, publishes one JSON
message on `logs.snmp`, and waits for the acknowledgement. `EventWriter` decodes
the JSON, runs the seeded `snmp_severity` Zen rule through a NIF, and writes a
log row to StarRocks or CNPG.

Related changes:

- `refactor-collectors-onto-shared-ingest-pipeline` defines the shared receive and
  publish crates. trapd uses both and runs no rules engine.
- `add-zero-copy-log-receivers` owns accelerated receive backends and how they
  are selected.
- `scale-alert-evaluation-pipeline` defines block subjects, load coalescing and
  redelivery rules for telemetry.
- `add-rust-telemetry-writer` (proposed, issue #7829) replaces the Elixir
  EventWriter with a Rust writer, the `serviceradar-telemetry-writer` service,
  coalesces loads there, and stops redacting
  stored records on the write path.

In this document "the writer" is the component that stores traps: EventWriter
until the Rust writer is released, then the Rust writer.

## Goals and non-goals

Goals: readable traps early, a large preloaded MIB set, uploads without a restart,
no silent loss, a 5 million traps per minute peak that is queued and then stored,
and no allocation per trap in the receiver.

Non-goals: accelerated receive backends (io_uring, AF_XDP), SNMP SET, SNMPv3
traps, and a general rule engine for traps.

## Decision 1: Readable names come first

Names need only the compiled catalog and exact field values. They do not need the
new engine. Core and web-ng translate rows when they are read, so traps already
stored become readable too. The engine later writes the same names at receive
time, using the same Rust reader.

## Decision 2: MIB sources and releases

Sources live in `carverauto/serviceradar-mibs`, not in this repository, so a
checkout stays small and MIBs can change without a product release. The product
owner accepted shipping the full vendor set. Files whose notice restricts copying
are marked in the manifest, so a file can be withdrawn by name.

A release of that repository contains:

- the module sources, grouped in packs;
- the compiled catalog (Decision 4);
- a severity file: a reviewed list of notification names and severities, because
  SMIv2 defines none;
- the IANA Private Enterprise Numbers, so that a vendor has a name even when none
  of its MIBs is loaded;
- a signed index with a sequence number and a digest for each file.

Its release workflow builds the catalog with a pinned release of our compiler.
ServiceRadar pins a MIB release by digest and puts the same files in its images
and packages, so there is one build and one set of bytes.

**Packs.** A pack is one vendor directory, or one product line where a vendor ships
two versions of a module. Different vendors reuse module names: 248 module names
in the repository have more than one content, and Nokia alone has 57 between its
two switch operating systems. A module is therefore identified by pack, name and
digest. An import is looked up in the same pack, then in the standard modules,
then in other packs with a warning.

## Decision 3: The compiler is `mib-rs`, in its own process

`mib-rs` 0.10.0 (Rust, MIT or Apache-2.0) was run on two real collections:

| Collection | Objects | Notifications | v1 traps |
| --- | --- | --- | --- |
| Cisco SMIv2, 1,633 modules | 99.84% | 99.95% | 100% |
| LibreNMS, one copy of each of 4,820 modules | 99.47% | 99.78% | 97.50% |

A separate text resolver agreed on all 151,632 Cisco OIDs that it could compare.
`gomib` gives almost identical results, but it has the same author, so that
agreement is weak evidence. These figures are for permissive mode, which we use.
Strict mode recovers fewer than 99% of objects.

It has weaknesses that we must handle:

- **A small crafted file can abort the process**, by exhausting the stack or by a
  huge allocation. Rust cannot catch this. Every compile, including the release
  build, runs in a small static binary that sets its own memory, CPU and output
  limits before it reads input. It never runs inside the BEAM.
- **One typo can lose a whole module.** A stray full stop drops all 112 objects of
  one Cisco module.
- **A module whose name starts with a lowercase letter is skipped without a
  message.** Three files in our repository are affected.
- **A name defined twice in one module gets the last OID** without a diagnostic.
- **Results depend on file order.** We always pass an ordered source list and
  choose the winning name for a shared OID ourselves.

We carry a pinned copy with fixes for nesting depth, range expansion, OID length,
recovery after a stray token and lowercase names, and offer them upstream. Long
import chains and long type chains are followed without recursion, and mass
duplicates are refused before compiling.
The project is young and has one main author, so we plan to maintain this copy.

## Decision 4: The catalog

Three immutable files, each named by its SHA-256 and listed in the index:

- **Hot file**, used by trapd, core and web-ng: a hash table keyed by encoded OID,
  with names, enumerations, display hints, units, notification objects and
  severity. It includes plain nodes, so enterprise and identity OIDs have names.
- **Detail file**, used by core: descriptions, syntax text, module information and
  the parent and child index.
- **Source set**, used by core's compiler: module text, so that an upload can
  import a shipped module.

A prototype with objects and notifications only took 10.7 MB for the Cisco set and
76.3 MB for the LibreNMS set. The real hot file will be larger. trapd holds two
during a swap, so its 512 MiB memory limit is reviewed when the size is known.

The file is read into one aligned buffer and validated in full before use. It is
not memory-mapped, because a truncated mapped file would crash the process.

**Which name wins.** Operator modules, then standard modules, then the pack that
declares the enterprise number, then other packs in manifest order, then the
newest revision. Losing names are kept in the conflict report. A name that only
labels a step inside another OID, such as `{ enterprises acme(9) 1 }`, does not
define that OID: it loses to every definition and is left out of an operator
layer. Within one pack, a newer plain identifier keeps the type, enumeration and
notification objects of the full definition of the same OID. A severity comes
from the definition that gives the entry its kind, never from another pack.

**Layers.** Operator uploads and severities are a separate layer in CNPG that never
edits the shipped files. Core compiles only the uploaded modules into an operator
layer file. It never recompiles the whole collection. Every reader loads two files,
the shipped hot file and the operator layer, and looks the operator layer up first.

**Who loads it.** Core imports the detail file into CNPG for search. Each core and
web-ng node loads the hot file through a NIF with a supervised loader modelled on
`ServiceRadar.PrefixTags`, which reloads on PubSub. web-ng is a separate image, so
it carries the shipped files too.

## Decision 5: Distribution

1. **Repository to core.** Same method as `ServiceRadar.VulnerabilityData`: signed
   index, objects named by digest, index committed last, older sequence refused,
   and an offline bundle. Downloads use `ServiceRadar.HTTP.EgressClient`. The index
   is signed with an Ed25519 key used only for MIB releases. Its public key and an
   offline recovery key are compiled into core.
2. **Shipped catalog.** The full shipped catalog is part of the trapd, core and
   web-ng images. It is never stored in NATS by default.
3. **Core to trapd.** Only the operator layer goes through a NATS object bucket,
   under its digest, then a small key-value pointer is written last. Each version
   has a size limit. The upload page refuses a larger one with a clear message.
   The bucket keeps the current and the previous version.
4. **Updates between releases.** Core uses a library update at once, so rows are
   translated further when they are read. trapd receives it through NATS only in
   profiles that reserve room for it (`small` and larger). In `tenant-2g` and
   `compact`, trapd gets a newer shipped catalog with the next image, and the
   update page says so.
5. **Activation.** trapd verifies the digest, stores the file in its state
   directory, validates it and swaps it in between batches. A failure keeps the
   current files. It records which files it activated, so a restart without a
   broker returns to them, also after a rollback.

Reading the hub's buckets through an edge leaf depends on tasks 2.1 to 2.3 of
`refactor-collectors-onto-shared-ingest-pipeline`. Until then an edge trapd uses
its shipped catalog without the operator layer, and rows are translated further
when they are read.

## Decision 6: Translate in Rust, inside the receiver

| Option | For | Against |
| --- | --- | --- |
| **Rust in trapd (chosen)** | One pass from datagram to finished record. Shares the catalog reader with core. | The catalog must reach each receiver. |
| Elixir in EventWriter | The catalog stays in one place. | Every trap is decoded, enriched and encoded again, where the write path is already slowest. |
| A new service between two subjects | Isolated. | A second broker hop and one more service to run. |
| Go | Good SNMP libraries. | A garbage collector on the hot path. The shared receive and publish code is Rust. |

## Decision 7: Workers, order and the receive interface

```
 worker:  UDP socket -> receive buffers -> decode -> translate -> batch per block
              one thread, own state, no locks, no async runtime      |
                                                        bounded channel, eventfd
                                                                     v
          publisher thread: async-nats, one batch in flight per block, retry
                                      | not acknowledged
                                      v
                                 disk spool
```

- **State machines.** Decoder, translator, batcher and inform tracker receive bytes
  and time, and return records and actions. They never touch a socket or a clock.
- **Receive interface.** One trait with two methods: `turn`, which waits and hands
  each datagram to a callback, and `reply`, which answers an inform. The borrow in
  the callback is the buffer lease, so a slow broker cannot hold a receive buffer.
- **What crosses threads.** Only sealed batches and their outcomes, through ordinary
  bounded channels.
- **Zero-copy.** The backend copies a datagram once, from the kernel into a receive
  buffer. After that the decoder borrows from the buffer and the translator writes
  the finished record once, into the batch.
- **Decoder.** A small strict decoder replaces `snmp2`, whose varbind iterator stops
  at the first bad varbind as if the list had ended. `snmp2` stays as the comparison
  in property tests. It accepts what SNMP allows for an OID, at most 128 arcs of 32
  bits, and reads the PDU by its own type, also when the version in the header does
  not fit that type.

**Order limits how work is spread.** With several `SO_REUSEPORT` sockets the kernel
hashes the source port as well as the address. A device that uses a new port for
each trap could then have a linkDown and its linkUp published in the wrong order. So:

- The default is **one receive worker**. It keeps order without extra machinery, and
  covers a relay or address translation that sends everything from one address.
- More workers are allowed only with a socket filter that hashes the source address
  alone. It needs no privilege according to the kernel source, and must pass a
  kernel test for IPv4 and IPv6 first.
- Task 6.2 measures one worker. If it cannot take the burst target, the default
  becomes several workers with the filter.

**No Longshore dependency.** Longshore is an object storage
client, and extending it for UDP would widen its scope. We copy two small files (a
seeded random generator and an allocation guard, Apache-2.0) and reuse ideas.

## Decision 8: Receive backend

The UDP part of the shared receive crate is built here, with trapd as its first
user. Syslog and flows adopt it later.

This change builds one backend behind the receive trait: `recvmmsg` through `nix`.
It is allowed by the default container profiles and must meet the capacity target
alone.

No io_uring backend and no backend selection are built here. io_uring is unmeasured
and may gain little: its multishot receive still calls the socket code once per
datagram and makes the same copy, and mainly saves system calls.
`add-zero-copy-log-receivers` owns accelerated backends. trapd can use one through
the receive trait if a measurement there shows a gain.

Rules for the backend:

- Buffers hold the largest UDP datagram, and a cut datagram is counted.
- The drop total is read from the socket (`SO_MEMINFO`) about once per second and
  once before closing. It includes checksum errors, wraps at 32 bits and does not
  see drops before the socket.
- **The node must allow a large socket buffer.** `net.core.rmem_max` is a node
  setting that a pod cannot change, and the kernel default holds only a few
  milliseconds of traffic at the target rate. The engine requests 8 MiB, reports
  what it was granted, and warns when it is less.
- An empty UDP datagram, which anyone can send, is counted as malformed and
  reception continues.

## Decision 9: Stream, publishing and spool

- **Stream `SNMP_TRAPS`**, subjects `traps.snmp.v1.<partition>.b<block>`. The
  partition name is encoded reversibly into one safe subject token. The block is
  hashed from the source address with the layout in
  `scale-alert-evaluation-pipeline`. A batch holds one partition and block, in
  arrival order. The writer's filters stay per block, across partitions.
- **Core owns the stream.** Core is the only component that creates or reconciles
  `SNMP_TRAPS` and its per-block consumers. The writer only binds to them and
  never creates or changes them. The stream has a finite size, refuses new messages when it
  is full, has no age limit, and frees space when a batch is stored. Its consumer
  has no delivery limit and backs off, so a store outage delays traps and never ends
  them.
- **Trust.** The writer requires the `otlp-normalized-v1` schema header on this
  subject, never reads JSON there and never runs Zen. The NATS credential of a trap
  receiver, and of an edge leaf, may publish only to its own partition's trap
  subjects, so the broker enforces the partition. Every other identity with a
  wildcard publish grant is denied `traps.snmp.v1.>`. The writer reads the partition
  from the delivered subject, never from a header or the record, and ignores
  `Sr-Agent-Id` and `Sr-Partition` on this subject. No agent is claimed: the record
  names the collector only as descriptive text, not as an identity. Today the leaf
  may publish to `>`. The broker lets any matching deny win, so a leaf that keeps
  `>` cannot be limited to its own partition's trap subjects. Replacing `>` with a
  complete list of the subjects a leaf forwards is a separate security change with
  its own proposal, because it touches every edge collector. That leaf permission
  change is therefore the first prerequisite of the switch. Tasks 6.1 to 6.12 land
  without changing what a deployed trapd publishes. Task 6.14 then switches hub and
  edge receivers together, in one release, and no binary has two output formats.
  Until then every trapd keeps today's behaviour on `logs.snmp`, the leaf is denied
  `traps.snmp.v1.>`, and names still appear because rows are translated when they
  are read.
- **Order.** The publisher keeps at most one unacknowledged batch per partition and
  block, and runs blocks in parallel. A block with spooled batches publishes those
  first, oldest first, and new batches of that block join the end of its spool.
  Other blocks continue.
- **Batches** close at 256 records, 256 KiB or 100 ms and are compressed with zstd.
  A larger record gets a batch of its own, because a record cannot be split and a
  trap is never thrown away for its size. The writer limits the decompressed size.
- **Retry** reuses the bytes and the message ID. A long outage outlasts JetStream's
  duplicate window, so the stream may hold a batch twice. The writer derives row IDs
  from the message ID and the position in the batch, never from arrival, so a late
  or repeated batch after a reconnect is stored once under its own timestamps. The existing
  publisher gives up after 90 seconds and ends the process; trapd hands the batch to
  the spool instead. The shared publish crate makes no ordering promise today, so
  the per-block order above is added to it as an option.
- **Spool.** Written when a batch is refused or not acknowledged. It needs a
  persistent volume to survive a pod replacement, and the status page says whether
  it has one. On shutdown, open batches are published or spooled before exit.
- **Informs** are answered only when the batch is stored in the hub's stream or
  synced to a persistent spool. A retransmitted inform is recognised by address, port,
  request ID and a hash of the message, and stored once. The hash is needed because a
  device that restarts can use the same request IDs for other informs. A stored
  inform is remembered for two minutes. When 65,536 informs are remembered, the one
  stored longest ago is forgotten first. Only when all of them still wait for their
  batch, or the held answers reach 16 MiB, is a new inform stored without an answer.
- **Edge.** An edge trapd waits for the hub's acknowledgement, not the leaf's, because
  nothing copies a leaf's stream to the hub.
- **No limit per source address.** Addresses can be forged or shared behind NAT.
  Identical repeated traps are stored individually.

## Decision 10: Bulk storage

Traps stay log rows, so log queries, promotion rules and retention keep working.
What was measured, on one StarRocks pod with 8 CPUs, local disk and one replica:

| Test | Result |
| --- | --- |
| 100,000-row loads into a separate trap table | 83,333 rows/s for 5 minutes, no failed load |
| Today's logs table and 32 MiB loads | Loads began failing after about 3 minutes with "too many versions" |
| EventWriter's work per trap row | About 320 microseconds on one laptop core; more than half of it is secret redaction |

This supports bulk writes. It is not a rating: runs were short, the data was
repetitive, and production uses shared storage. Too many small loads broke the logs
table, not the row rate, and EventWriter is the first limit.

**No redaction needed.** Trap rows need no write-path redaction: the receiver
already leaves out the community. This change does not depend on redaction.

**Where loads are built.** The bulk loads, their limits and their load share are
built once, in `serviceradar-telemetry-writer` (`add-rust-telemetry-writer`), which consumes the
trap stream. No second batcher is built in Elixir. Until that writer is released,
EventWriter stores the trap stream with its existing Logs path. That is correct, but
it does not claim the target rate.

The Rust writer, for traps:

1. Loads by row count, bytes and age: up to 45,000 rows or 96 MiB, or 2 seconds.
   StarRocks refuses JSON loads over 100 MiB by default.
2. Has its own share of concurrent loads and waiting memory for traps, so a trap
   storm cannot block other data.
3. Treats "too many versions" and "memory limit exceeded" as temporary. Today
   EventWriter retries them without a pause and drops them after five attempts.
   #7823 makes a store outage or overload never discard telemetry, and is an early
   task.

**Then we measure** the Rust writer for at least an hour on shared storage with
three compute nodes. The gate: a 30-minute peak (150 million traps) is stored within
four hours. If it fails:

- Loads fail with the logs table: move traps to their own table with primary key
  `(timestamp, batch_id, batch_seq)`, and let log queries read both.
- The writer's CPU is the limit: improve the Rust writer's load encoding or run
  more writer replicas, which take blocks of the trap stream.

Having trapd build finished StarRocks rows was rejected. It would let an edge sender
claim another partition, need separate handling for CNPG, and risk broken rows from
arbitrary trap bytes.

CNPG installs use the same path up to the insert. Their rate is measured separately.

**Queue size.** 150 million traps take very roughly 20 to 50 GB compressed, which only
the largest profile can hold. The trap stream and the operator layer bucket have a
finite size in every profile, `compact` included, as does the operator layer's
pointer bucket. In `tenant-2g`, `compact` and `medium` they come out of `events`,
and in `medium` so does the library update bucket. This makes the `events` buffer
shorter there.
The exact sizes are set by task 6.5 with the render check, once the operator layer
has been measured. The documentation states how long each profile lasts at the full
rate.

## Decision 11: The stored record

- `event_name`: `IF-MIB::linkDown`.
- `body`: a readable sentence, for example
  `linkDown from 192.0.2.10: ifName ethernet7, ifOperStatus down`.
- `attributes.snmp.trap`: OID, name, module, and whether it was resolved.
- `attributes.snmp.varbinds[]`: the existing `oid` and `value`, plus name, instance,
  type, display value, and raw bytes where they differ, except for
  `snmpTrapCommunity`. After a varbind that cannot be decoded, its position and the
  number of bytes left are recorded, not the bytes. Raw packet bytes are never
  published, stored or logged. An oversized trap is published with its decoded
  fields and no translation.
- `attributes.snmp.vars`: object name to display value, for promotion rules. When a
  name repeats, its key includes the instance.
- `attributes.snmp.catalog`: the digests of the shipped catalog and the operator
  layer that translated it.
- `attributes.device_uid`: added by core, because trapd has no inventory. Core matches
  the source address and the partition from the subject against confirmed device
  addresses. When the Rust writer stores traps, it matches against a snapshot of
  those addresses that core publishes. Without a
  unique match the field is left out.

**Severity** comes from the notification's catalog entry: the operator's value, then
the shipped value, otherwise informational. An operator sets it on the notification's
page in the MIB browser.

This changes alerting in both directions. Traps have no severity today. They will
start to match rules on severity text. They will also stop matching rules with a
numeric minimum above their severity, because a missing number currently passes every
threshold. At upgrade, core lists the enabled rules that are affected.

## Decision 12: Browser and walker

**Browser.** `/diagnostics/mibs`, with a stable address per object. The tree loads
children on demand.

**Walker.** `/diagnostics/snmp-walk` and an action on the device page.

- The session model follows camera PTZ: owned by the viewer, cancelled when the page
  closes, and gated on an agent and gateway capability.
- The agent sends one page of about 48 KiB when the viewer asks for it, so no row
  limit is needed.
- The agent uses GETBULK, or GETNEXT for SNMPv1, directly. The library's walk function
  treats several SNMP errors as a normal end, which would show a partial table as
  complete. The same behaviour affects existing polling and gets its own issue.
- Credentials use a short-lived broker grant for the device address, which the agent
  checks itself. A credential stored inline on a device, target or profile cannot use
  a grant. The walker says so and links to the page that converts it.
- It accepts an inventory device, not a typed address. A typed address would let a
  user send a stored community string to a host of their choice.

## Decision 13: Showing that reception works

- trapd publishes its counters, granted buffer size, spool level and catalog
  digest on `metrics.trapd.<instance>`. Source addresses are never metric labels.
- Core computes the last trap time per source from stored rows, so it survives
  restarts and covers all replicas. This part needs no new engine and ships early.
- One event is raised when traps from **all** sources stop for a configured period
  (24 hours by default). A quiet device is normal, so a single source raises nothing
  unless an operator asks for it.
- The trap service's chart default changes from `externalTrafficPolicy: Cluster`, which
  hides the device address, to `Local`.

## Risks

| Risk | Handling |
| --- | --- |
| Storage falls behind during a storm | Queue, show backlog and age, measure the drain rate (Decision 10) |
| One worker cannot take the burst | Several workers with the source-address filter (Decision 7) |
| The node allows only a small socket buffer | Reported and warned; the installation guide states the setting |
| All traffic reaches one node behind a layer 2 load balancer | Size one replica for the full rate; others provide failover |
| `Local` traffic policy drops traps on nodes without a trapd pod | The load balancer must announce only nodes that run one; tested and documented |
| A vendor objects to a published MIB | Restricted files are marked and can be removed by name; published images cannot be recalled |
| `mib-rs` is abandoned | We already carry our own copy; `gomib` can write the same catalog |
| A wrong upload mistranslates traps | Preview, conflict report, confirmation, removal and rollback; raw values are always stored |

## Migration

1. Community strings are removed from trapd, core and the seeded rule first.
2. After the leaf permission change, one release switches hub and edge trap
   daemons to their own subject (task 6.14). Core keeps reading `logs.snmp`, so a
   trap daemon that has not been upgraded still delivers.
3. In that release, the rule editor stops offering `logs.snmp` and
   shows a notice for each custom trap rule.
4. One release later, core stops evaluating Zen for `logs.snmp` and stores older JSON
   with the built-in mapping. The seeded `snmp_severity` rule and the trap passthrough
   rule and template are removed.
5. Stored rows are not rewritten. They are translated when read, and community strings
   in them are hidden until retention removes them.

## Assumption

Traps keep the log default of one year. The product owner can set a shorter period.

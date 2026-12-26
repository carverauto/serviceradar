# Change: Add a high-rate SNMP trap engine, a MIB library and a MIB browser

## Why

ServiceRadar receives SNMP traps and stores them untranslated. An operator sees
`1.3.6.1.6.3.1.1.5.3` and `INTEGER: 2` where they need "linkDown" and "down".
Issue #3018 described trap enrichment in May 2026 and was closed without being
built. It left out MIB compilation, a browser and a walker.

The trap daemon (`rust/trapd`) also has defects that no translation can repair:

- **It handles one trap at a time.** It waits for the JetStream acknowledgement
  before it reads the next datagram. At an assumed 2 ms per acknowledgement that
  is about 500 traps per second per replica.
- **It loses the identity of every SNMPv1 trap.** The enterprise, generic and
  specific codes are parsed and then discarded.
- **It corrupts binary values.** MAC addresses, dates and engine IDs pass
  through a lossy UTF-8 conversion and cannot be recovered.
- **It loses traps without saying so.** A failed publish drops the trap or ends
  the process, a malformed varbind hides every varbind after it, and informs are
  never answered.
- **It stores the SNMP community string in plain text** in log attributes, which
  every role can read by default.
- **It cannot show that it is working.** A receiver that has had no traps for
  weeks looks the same as a healthy one.

## What Changes

- **Readable traps first.** Names, enumerations and descriptions appear in the UI
  for stored and new traps before the receiver is rewritten.
- **A large preloaded MIB library.** MIB sources live in the public repository
  `carverauto/serviceradar-mibs`, which holds about 7,000 modules from about 400
  vendors. ServiceRadar pins a release of it and ships the compiled catalog in
  its images and packages.
- **Operator uploads.** Operators add, replace and remove MIB files or archives in
  the UI, see why a module did not load, and activate the result without a
  restart.
- **Updates between releases.** Core syncs signed MIB releases from that
  repository. The same files can be uploaded by hand where there is no internet
  access. The shipped catalog is never stored in NATS by default; only the
  operator layer is, and trap daemons in `tenant-2g` and `compact` get an update
  with the next image.
- **MIB browser and SNMP walker** in the web UI.
- **No bare OIDs in the UI.** The listed pages show an object's name first.
- **New trap engine in Rust.** Protocol code performs no I/O, each receive worker
  owns its socket and state, and handling a trap allocates no heap memory after
  start-up. It receives through ordinary batched sockets behind the shared receive
  interface; accelerated backends stay in `add-zero-copy-log-receivers`.
- **One switch.** Replacing the edge leaf's `>` publish grant with a complete list
  of forwarded subjects is a separate security change and the first prerequisite.
  After it, one release switches hub and edge trap daemons to the new subject and
  format together. Until then every trap daemon publishes as today on `logs.snmp`,
  and names still appear because rows are translated when they are read.
- **Bulk writes.** The `serviceradar-telemetry-writer` service of `add-rust-telemetry-writer` stores traps in
  large loads with their own load share. Until it is released, `EventWriter`
  stores the trap stream through its existing Logs path. Trap rows need no
  write-path redaction.
- **BREAKING:** `attributes.snmp.community` is no longer stored.
- **BREAKING:** custom Zen rules on `logs.snmp` stop affecting traps as soon as
  the new trap daemon is deployed. They still apply to traps from older daemons
  for one release.

## Capacity target

5 million traps per minute (about 83,000 per second) from at least 100,000 sources
is treated as a storm peak, not a normal rate. The engine receives, translates and
durably queues that peak for 30 minutes, and core stores all of it afterwards.
The rate at which core stores traps is measured and published separately for
StarRocks and CNPG.

## Impact

- New specs: `snmp-trap-ingestion`, `snmp-mib-library`, `snmp-mib-browser`.
  Changed specs: `snmp-checker`, `jetstream-storage-budget`.
- Edited in the same pull request, so that no two active changes disagree:
  - `refactor-collectors-onto-shared-ingest-pipeline`: its section 6 and trap
    design now point here. trapd becomes the first user of the shared receive
    crate.
  - `accelerate-log-ingestion`: names the trap subject as a trusted subject.
  - `scale-alert-evaluation-pipeline`: names the trap stream beside the logs
    stream.
- AF_XDP stays in `add-zero-copy-log-receivers`. SNMPv3 traps stay in the
  separate, unmerged change `accept-authenticated-snmpv3-traps`.
- Affected code: `rust/trapd`, new `rust/snmp-mib`, `rust/snmp-mib-compiler`,
  `rust/snmp-trap` and shared receive crate, `rust/flowgger` (publisher extraction),
  `elixir/serviceradar_core`, `elixir/web-ng`,
  `elixir/serviceradar_agent_gateway`, `go/pkg/agent`, `go/pkg/cli`,
  `go/pkg/edgeonboarding`, `proto/monitoring.proto`, the Helm chart, Compose and
  the trapd packages.

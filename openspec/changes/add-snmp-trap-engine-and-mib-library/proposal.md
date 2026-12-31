# Change: Add a high-rate SNMP trap engine, a MIB library and a MIB browser

## Why

ServiceRadar receives SNMP traps and stores them untranslated. An operator sees
`1.3.6.1.6.3.1.1.5.3` and `INTEGER: 2` where they need "linkDown" and "down".
Issue #3018 described trap enrichment in May 2026 and was closed without being
built. It left out MIB compilation, a browser and a walker.

[Tasks 2.1 through 2.4](tasks.md#2-stop-losing-data-with-todays-daemon) cover
the fixes already made to the current daemon. Translation alone cannot address
the remaining limitations:

- **It handles one trap at a time.** It waits for the JetStream acknowledgement
  before it reads the next datagram. At an assumed 2 ms per acknowledgement that
  is about 500 traps per second per replica.
- **It does not retry failed publications or acknowledge informs.** See the
  [trapd counters](../../../rust/trapd/README.md#counters) for how to monitor
  delivery failures.

## What Changes

- **Clean up previously stored communities.** An upgrade schedules one
  maintenance job to mask historical SNMP communities in the stores that
  contain them, including copies in alerts, notifications and actions. This
  permanently replaces matched text. Readers keep masking during cleanup.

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
- **One format.** Hub and edge receivers send zstd-compressed OTLP protobuf
  to the `SNMP_TRAPS` work queue. Core provisions queues, including those on
  enrolled leaves that have a trap collector. Leaf credentials deny direct
  trap forwarding. The hub sources the leaf stream across its JetStream domain.
- **Bulk writes.** The Rust telemetry writer validates the schema, decodes
  partition names and stores the batches using its reusable buffers.
- **BREAKING:** trapd has no JSON output or output mode. The trap record omits
  communities. Trap subjects do not run Zen rules. Use stored log fields for
  event promotion and alert matching.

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

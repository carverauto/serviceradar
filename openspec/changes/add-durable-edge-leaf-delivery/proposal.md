# Change: Deliver telemetry an edge leaf stored while it was cut off from the hub

## Why

A collector at an edge site publishes to a NATS leaf at that site. While the
leaf is connected to the hub, each message is stored on the leaf and is also
passed along live to the hub, where EventWriter reads it.

When the connection is down, the leaf still stores the message and
acknowledges it. The collector is finished with it. When the connection
returns, NATS resumes passing along new messages only. **Nothing ever reads the
ones the leaf stored in between, so they never reach ServiceRadar, and nothing
reports them missing** (#7836). They stay on the leaf until its limits delete
them.

This is not a NATS defect. A leaf connection and JetStream storage are separate
features, and an application has to read the leaf's storage or replicate it.
ServiceRadar does neither.

The live path causes two more problems:

- A leaf holds the publish and subscribe grant `>`. It can publish any subject
  into the hub except a short deny list, and it receives other sites' telemetry.
- A collector can get its acknowledgement from the hub or from the leaf,
  whichever answers first.

## What Changes

- **EventWriter reads each leaf's stored messages directly.** Core creates
  durable consumers on the leaf's own streams, through the leaf connection.
  JetStream on the leaf remembers what has been read. After an outage of any
  length, reading continues where it stopped.
- **No copy on the hub.** There is no per-leaf hub stream, mirror or source, and
  no new hub storage to size.
- **Managed leaves only.** An unmanaged leaf is not switched, and its site shows
  that it is not durable.
- **One path.** For a leaf that is read this way, telemetry no longer crosses the
  connection live, so nothing arrives twice.
- **BREAKING (security):** the leaf's `>` grant is replaced by the exact subjects
  it needs. This is the prerequisite that
  `add-snmp-trap-engine-and-mib-library` task 6.14 waits for.
- **Leaf streams keep messages for 7 days.** Today the `events` stream drops
  messages after 30 minutes when the OTel collector runs. Sizes stay as packaged.
- **Operators can see it.** Each site shows, beside its connection status,
  whether its leaf is being read, how many messages are waiting and how many
  expired before they were read.

No operator action is needed for a managed leaf that is already installed. The
change is made on the hub side, and the leaf host is not touched.

## Impact

- Affected specs: new `edge-leaf-telemetry-delivery`; modified
  `observability-signals` (Leaf-Compatible Ingress Publishing).
- Affected code: a new leaf reader, `StableId`,
  `RetryLimit` and the BMP session projector in `serviceradar_core`;
  `ManagedComponentNatsPermissions` and `ManagedCertificateAuthorization`;
  `CollectorBundleGenerator`; flowgger and trapd stream limits and the trapd
  systemd unit; the CLI's `mergeManagedConfiguration`; core's NATS grants in the
  Helm chart; the edge site page.
- Related changes:
  - `add-rust-telemetry-writer`: the writer replaces EventWriter and must read
    leaves the same way. Task 7.3 adds the gate cases there.
  - `add-snmp-trap-engine-and-mib-library`: this change delivers its grant
    prerequisite and does not change its design. Today's edge `trapd` publishes
    `logs.snmp` to the leaf's `events` stream and is read like any other leaf
    message. Only the future `SNMP_TRAPS` engine, after that change's task 6.14,
    waits for the hub's acknowledgement.
  - `add-hosted-edge-leaf-connectivity`: this change delivers its open task 4.3
    for managed leaves.
  - `add-token-edge-leaf-onboarding`: this change owns the leaf's hub grant; that
    change refers to it. That change owns leaf onboarding, the removal of the
    unmanaged bundle and the site's connected or disconnected status, which the
    delivery state here is shown beside.
  - `refactor-collectors-onto-shared-ingest-pipeline`: its task 2.3 adds read
    access to the hub's rule bucket to the leaf grant when it ships.
  - `add-edge-record-stream-partitioning`: unaffected. Edge records do not use
    leaf streams.

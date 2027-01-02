---
title: gNMI Streaming Telemetry
---

# gNMI Streaming Telemetry

ServiceRadar collects high-frequency OpenConfig and vendor streaming telemetry
over gRPC Network Management Interface (gNMI) using `serviceradar-gnmi-collector`,
a shared-nothing Rust daemon built on `rust/jetstream-push`. It supports both
collector-initiated `dial_in` sessions and target-initiated `gnmidialout`
(`grpctunnel` over mTLS), zero-ZooKeeper high availability over NATS JetStream
KV, memory-only credential redemption, and unified OTel-aligned metrics plus
OCSF v1.7.0 events.

## Architecture Overview

ServiceRadar keeps gNMI configuration, coordination, secrets, and ingestion
decoupled so a collector deployed behind a site NATS leaf behaves identically to
a collector in the hub cluster:

```mermaid
flowchart TB
  subgraph ControlPlane["Control Plane (Hub)"]
    Core["core (Elixir)\nDesired-State Compiler + Credential Broker"]
    CNPG["CNPG\nencrypted credentials + gNMI profiles"]
    HubNATS["NATS JetStream (Hub)\nKV_serviceradar-gnmi-desired"]
  end

  subgraph EdgeOrHub["Collector Pool (Hub or local-leaf Site)"]
    LeafNATS["NATS JetStream (local domain)\nKV_serviceradar-gnmi-desired (mirror)\nKV_gnmi_block_leases (local)"]
    C1["gnmi-collector Replica 1\n1 OS thread + LocalSet/core"]
    C2["gnmi-collector Replica 2\n1 OS thread + LocalSet/core"]
  end

  subgraph Network["Managed Switches / AI Fabric"]
    SW1["Switch A (dial_in :6030 / :9339 / :57400)"]
    SW2["Switch B (dial_out grpctunnel mTLS)"]
  end

  subgraph Ingest["JetStream-First Telemetry Pipeline"]
    JS["JetStream Streams\nmetrics + events"]
    TW["rust/telemetry-writer\nSection 5 subject-authority check"]
    SR["StarRocks (when enabled) / CNPG (fallback)\ntimeseries_metrics + ocsf_events"]
  end

  CNPG --> Core
  Core -->|"serviceradar.gnmi.desired_target.v1\n(no raw secrets)"| HubNATS
  HubNATS -->|"JetStream mirror\n($JS.hub.API)"| LeafNATS
  LeafNATS <-->|"128-block CAS leases\n(gnmi_block_leases)"| C1
  LeafNATS <-->|"128-block CAS leases\n(gnmi_block_leases)"| C2
  C1 -.->|"redeem grant_id in RAM\nserviceradar.control.gnmi.credentials.redeem"| Core
  SW1 <-->|"TLS/ALPN h2 gNMI Subscribe"| C1
  SW2 -->|"mTLS grpctunnel reverse Subscribe"| C2
  C1 -->|"MetricBatch + OCSF protobuf\n(rust/jetstream-push)"| JS
  C2 -->|"MetricBatch + OCSF protobuf\n(rust/jetstream-push)"| JS
  JS --> TW --> SR
  JS -->|"Collector lifecycle events"| Core
  Core -->|"Target assignment status"| CNPG
```

Key architectural properties:

- **NATS KV desired-state (`serviceradar-gnmi-desired`)**: Core compiles
  assignments and gNMI profiles into `KV_serviceradar-gnmi-desired` under
  `pool.<pool_id>.target.<b64url(device_uid)>` (using `URL_SAFE_NO_PAD` because
  NATS subjects forbid `:` in `device_uid`). On `local-leaf` sites,
  `NatsLeafConfigGenerator` provisions a local JetStream mirror sourced from
  `$JS.hub.API` so edge collectors retain desired target assignments across WAN
  disconnects. The leaf needs `$JS.M.>` for mirror deliveries. Edge collectors
  need `STREAM.INFO`, `STREAM.CREATE`, and `STREAM.UPDATE` for both `metrics` and
  `events` under `$JS.API` and `$JS.<domain>.API` because NATS 2.14 checks local
  stream requests against `$JS.API`.
- **Zero-ZooKeeper 128-block fenced leases (`gnmi_block_leases`)**: Replicas in
  a pool or HA pair coordinate exclusively through `KV_gnmi_block_leases` in the
  collector's **local** JetStream domain (`$JS.API` on hub,
  `$JS.edge_<site_id>.API` on leaf). Targets map deterministically via
  `block_for_key(device_uid) -> 000..127` (`u128` presence masks, strict
  monotonic `fencing_token` CAS, and graceful `release_handoff` drain).
- **Memory-only credential redemption (`CredentialBrokerGrant`)**: Desired-state
  entries carry zero passwords. Each target carries only a scoped
  `credential_grant` reference (`grant_id`, `secret_ref`, `purpose: "gnmi_subscribe"`,
  `expires_at`). The collector redeems `grant_id` into RAM over NATS
  request-reply (`serviceradar.control.gnmi.credentials.redeem`) or mTLS Core
  HTTP (`POST /api/edge/gnmi/credentials/redeem`). Core proactively renews grants
  at `<= 50%` remaining TTL and publishes updated KV revisions so healthy gNMI
  streams stay up without interruption.
- **Shared-nothing worker runtime + `rust/jetstream-push`**: Each collector
  worker pins one OS thread, a Tokio `current_thread` `LocalSet`, and one
  `jetstream_push::Publisher` socket per selected core. Each subscription
  shares one point arena across its metric mappings, so point storage scales
  with the batch byte limit. The warmed mapping loop decodes borrowed protobuf
  frames without heap allocations.
- **JetStream-first ingestion**: All gNMI metrics and OCSF events publish to
  JetStream first. For storage, `rust/telemetry-writer` validates the
  partitioned metric batches against the partition, collector and device
  in the NATS subject. Telemetry lands in StarRocks when enabled or CNPG
  otherwise. Collectors never write directly to CNPG or StarRocks.

## Deployment and Enrollment

### Edge native add-on delivery (recommended)

For edge sites and lab pools, deliver `serviceradar-gnmi-collector` as the
signed first-party native add-on **`gnmi-collector`**
(`serviceradar-addon-gnmi-collector`, capability `gnmi-collector:v1`, binary
`serviceradar-gnmi-addon`). Running the collector as an unprivileged
`agent-sidecar` add-on (`run_as: serviceradar`) lets operators approve,
configure, health-check, and upgrade edge collector pools from
**Settings > Agents > Add-ons** without hand-maintaining Docker containers or
standalone systemd units:

- **Pre-stop validation & idempotent reconfigure**: `serviceradar-gnmi-addon`
  validates every incoming configuration before touching a running daemon and
  computes a canonical SHA-256 hash so identical reconfigurations are zero-downtime
  no-ops with no lease drop.
- **Bounded graceful lease handoff**: On reconfigure or signed upgrade, the
  add-on signals graceful shutdown and waits within a bounded drain window so
  the collector releases its 128-block leases cleanly before exit.
- **Health-gated upgrades and automatic rollback**: Live `Health()` reports
  `running`, `unconfigured`, or `failed` (without leaking secrets). If a newly
  deployed bundle fails health checks, `serviceradar-agent` rolls back
  automatically to the prior signed version.
- **Dual NATS mTLS modes**: Supply either host-enrolled file paths
  (`ca_file`, `cert_file`, `key_file`) or control-plane-injected inline PEMs
  (`ca_pem`, `cert_pem`, `key_pem`), which are materialized to mode-`0600`
  private tempfiles and removed automatically on reconfigure or shutdown. Mixed
  or partial TLS configurations are rejected.

Enroll the host collector identity with `srctl` (below) to provision its NATS
credentials and scoped permissions, then assign the approved `gnmi-collector`
package to the edge agent with a JSON configuration matching
`addons/gnmi-collector/config.schema.json`:

```json
{
  "pool_id": "pool-edge-01",
  "partition": "default",
  "workers": 2,
  "nats": {
    "url": "tls://nats.example.net:4222",
    "creds_file": "/etc/serviceradar/gnmi-collector/nats.creds",
    "tls": {
      "ca_file": "/etc/serviceradar/gnmi-collector/ca.pem",
      "cert_file": "/etc/serviceradar/gnmi-collector/client.pem",
      "key_file": "/etc/serviceradar/gnmi-collector/client-key.pem"
    }
  }
}
```

See [Native Add-ons](./native-addons.md) and
[Add-on Config Contracts](./addon-config-contracts.md) for package approval,
rollout, and schema contract details.

### Helm hub pool

Set `gnmiCollector.enabled=true` only when deploying a hub-side dial-in
collector inside Kubernetes. Both the base chart and the demo overlay leave
`gnmiCollector.enabled=false` by default in favor of edge native add-on pools.
When enabled, the chart defaults to one replica; set `gnmiCollector.poolId` to
match the gNMI profile (default `pool-core-01`). Each pod uses its name as the
replica ID for lease coordination.

The chart uses the collector's [runtime certificate](./tls-security.md#in-chart-certificate-generator)
to authenticate to the chart's NATS broker. It sets `NATS_INBOX_PREFIX` to
`_INBOX.gnmi-collector.<pool_id>` for request replies and publish acknowledgments.
Core provisions both hub KV buckets during desired-state reconciliation.

The dedicated NetworkPolicy allows DNS and NATS egress and no ingress by
default. Add Kubernetes egress rules for the intended device addresses and
ports under `gnmiCollector.networkPolicy.targetEgress`.

### Package enrollment for hub or leaf collectors

Enroll a `gnmi-collector` pool or HA pair using `srctl` (shipped in
`serviceradar-cli`) and `edge-onboarding` against either the central `hub` or a
site `local-leaf` NATS domain:

1. **Create the collector pool package(s)** in the web UI or via `srctl`:

   ```bash
   srctl collector create \
     --collector-type gnmi \
     --pool-id "fabric-east-01" \
     --target-nats local-leaf \
     --edge-site "site-east" \
     --ha-pair \
     --core-url https://serviceradar.example.com \
     --api-key "<api-key>"
   ```

   Use `--target-nats hub` (omit `--edge-site`) for a central hub pool,
   `--replicas <N>` for non-pair pools, or `--bearer "<token>"` instead of
   `--api-key`. The `create` command registers
   `ManagedComponent` records of type `gnmi-collector` (and `CollectorPackage`
   records of type `:gnmi`) bound to their host agents (`host_agent_id`) and
   scoped NATS permissions, and emits a `collectorpkg-v2:<token>` per replica.

   To preview the pool without provisioning packages, use `srctl collector render`.
   See the [CLI reference](./cli-reference.md) for file output options.

2. **Enroll the collector host(s)** using the generated onboarding token:

   ```bash
   sudo /usr/local/bin/srctl enroll \
     --core-url https://serviceradar.example.com \
     --token "collectorpkg-v2:<token>"
   ```

   Or pass `--collector-type gnmi` and pool flags to `srctl collector enroll`
   to redeem `collectorpkg-v2:<token>` and write `gnmi-collector.env` /
   `gnmi-collector.json` in one step:

   ```bash
   sudo /usr/local/bin/srctl collector enroll \
     --collector-type gnmi \
     --pool-id "fabric-east-01" \
     --target-nats local-leaf \
     --edge-site "site-east" \
     --core-url https://serviceradar.example.com \
     --token "collectorpkg-v2:<token>"
   ```

   Enrollment provisions mTLS certificates, `nats-collector.creds`, and pool
   configuration. For HA pairs, enroll two replicas with the same `pool_id`;
   they automatically partition the 128 blocks (`000..127`) across active
   presence masks.

3. **Security & NATS leaf boundaries**:
   - The Helm chart grants `serviceradar-core` permission to inspect and create
     the `KV_serviceradar-gnmi-desired` mirror and the local
     `KV_gnmi_block_leases` stream in each edge JetStream domain.
   - On a `local-leaf`, collectors read desired state from the local mirror of
     `KV_serviceradar-gnmi-desired` and renew leases on local
     `KV_gnmi_block_leases` without a WAN round-trip. Their KV permissions
     cover both the local client API (`$JS.API`) and the site API
     (`$JS.edge_<site_id>.API`, with hyphens removed from the site ID).
     Collectors cannot write desired state.
   - `ManagedComponentNatsPermissions` grants enrolled collectors telemetry
     publishing on `metrics.v1.*.gnmi.>`, `metrics.optical.dom`, `events.ocsf.gnmi.v1`, and
     `events.v1.*.ocsf.gnmi`, credential redemption on
     `serviceradar.control.gnmi.credentials.redeem`, and
     [capability probes](#stage-2-active-unary-capabilities-probe) scoped to
     `serviceradar.control.gnmi.probe.<pool_id>` when a `pool_id` is configured.
   - Raw telemetry subjects (`metrics.>`, `events.>`) remain denied on core-NATS
     leaf links; hub ingestion reads JetStream leaf streams through durable
     JetStream sourcing.

For general onboarding details, see
[Edge Agent Onboarding](./edge-agent-onboarding.md) and
[ServiceRadar CLI](./cli-reference.md).

## 2-Stage Zero-Touch Discovery and 3-Step Profile Workflow

ServiceRadar combines passive network detection with active capability probing
before starting subscriptions:

### Stage 1: Passive DPI (`gnmi.candidate`)

When `serviceradar-netprobe` observes TLS ClientHello traffic with ALPN `h2`
(`EXT_ALPN` `0x0010`) on gNMI ports (`6030`, `9339`, `57400`, `50051`), its
`gnmi_tls_alpn_h2` dissector emits a privacy-minimal `DpiEvent` with
`protocol: "gnmi.candidate"` and confidence `0.97` (outranking generic `tls_sni`
at `0.95`). Cleartext HTTP/2 prefaces do not trigger `gnmi.candidate`.

Core uses the destination IP of the ClientHello to identify the candidate
gNMI server, even when the collector initiates the connection. It adds
`gnmi_candidate` metadata to an existing device without changing DIRE identity
resolution and uses the server IP for the device and IP observable in the
OCSF Network Activity (`400199`) event. Core skips detections with a missing
or blank destination IP.

### Stage 2: Active Unary `Capabilities` Probe

Under **Device Details > Interfaces**, the **gNMI Streaming Telemetry** panel
appears for a gNMI candidate, a device with a profile assignment, or a device
with capability results or a probe error. Probe permission enables the
**Test Capabilities** button only when the panel is visible.

Choose **Test Capabilities** or call
`POST /api/v1/gnmi/capabilities/probe`. Core sends the request to one
collector on `serviceradar.control.gnmi.probe.<pool_id>` and listens for the
reply on `serviceradar.control.gnmi.probe_replies.<pool_id>.<token>` with a
fresh token per request. For a direct probe, run
`serviceradar-gnmi-collector --probe-capabilities <host:port>`. The CLI
contacts the device itself and needs NATS to publish the scan.

Both probes report `supported: true` when the target advertises
`openconfig-interfaces` (with or without a namespace prefix) and at least one
supported encoding. Compiled profiles prefer `PROTO`, then `JSON_IETF`, then
`JSON`. A JSON-only target can therefore
pass with `has_proto: false`. The report also includes RoCEv2 and transceiver
support, latency, supported models and gNMI version.

For either JSON encoding, send individual leaves. Metrics accept numbers or
quoted numbers matching the mapped type. Events accept plain strings, booleans
and unsigned integers. Objects, arrays, nulls and escaped strings are unsupported.

The collector publishes one Scan Activity (`6007`) for each completed probe,
including negative results. Check `unmapped.supported_encodings` for the
encodings the device advertised and `unmapped.has_proto` for PROTO support.
The success message can mention PROTO even for a JSON-only device.

Core caches valid replies and reports transport
errors separately. A capability report describes the device. It does not
confirm storage of the scan. Check the collector log for delivery failures.
The CLI prints the report and returns a nonzero status for an unsupported
target or a failed delivery. The request, reply and CLI report remain JSON.

### 3-Step Operator Profile Workflow

1. **Step 1 -- Credentials (`Settings -> System -> Security -> Credentials`)**:
   Create a `gnmi` credential (username/password, optional client certificate
   reference) and an agent/pool-scoped rule with purpose `gnmi_subscribe` and
   `verified_tls` policy. See [Credential Management](./credentials.md#gnmi).
2. **Step 2 -- Fleet gNMI Profile (`/settings/networks/gnmi`)**:
   Define an SRQL target selector (for example, `in:devices tags.role:leaf-switch`),
   choose an AI Fabric or standard preset (including Arista EOS, Nokia SR Linux,
   NVIDIA Spectrum-X / Cumulus Linux / NVOS, and SONiC) or custom
   `metric_mappings`, pick `dial_in` or `dial_out_grpctunnel`, and set
   sample/heartbeat intervals and port (`6030`, `9339`, `57400`, or `50051`).
   Saving, updating, or deleting a profile **automatically reconciles desired
   state to NATS KV** (`serviceradar-gnmi-desired`) without a manual sync step.
   The **Compiled Target Assignments** table shows each device's hostname and
   UID (linked to Device Details) alongside its source (`Profile`, `Override`,
   or `Standalone`) and live sync status.
3. **Step 3 -- Device Details > Interfaces**:
   Review discovered interfaces with the `gNMI` source badge (and
   `gNMI Candidate` badge on unconfigured candidates), run **Test Capabilities**
   ([capabilities probe](#stage-2-active-unary-capabilities-probe)),
   optionally adjust per-device or per-interface collection settings, and
   inspect the interface charts. With no favorites, the tab previews up to
   four gNMI interfaces automatically. Star interfaces to show your favorites
   instead.

### Per-Device and Per-Interface Ad-Hoc Collection Controls

In addition to fleet-wide profiles, operators can enable, tune, or scope gNMI
collection on an individual device directly from **Device Details > Interfaces**
or via the authenticated HTTP/JSON API:

- **Standalone or layered device overrides (`GnmiDeviceOverride`)**:
  - Enable gNMI ad hoc on a device that does not match any fleet profile, using
    unified `network_credential_secrets` / `network_credential_rules`
    references (`on_delete: :restrict`; no device-local secret columns).
  - Layer overrides on top of a matched fleet profile (custom sample/heartbeat
    intervals, extra OpenConfig subscriptions and `metric_mappings` with
    capability-aware quick-picks from `capabilities_cache`, or device-level
    pause/disable), and revert back to fleet-profile defaults at any time.
- **Per-interface scoping (`All` vs `Selected`)**:
  - `gNMI scope: All` (default) preserves wildcard subscriptions
    (`/interfaces/interface[name=*]/state/counters`).
  - `gNMI scope: Selected` lets operators toggle gNMI per interface, bulk
    enable/disable selected interfaces, and pick individual counters
    (`in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`,
    `out_discards`, `fcs_errors`, `mtu`, `oper_status`) backed by
    `InterfaceSettings` (`metric_source: :gnmi`), compiling keyed paths
    (`/interfaces/interface[name=<if_name>]/state/counters` and `oper-status`)
    with zero wire-contract changes to `rust/gnmi-collector`.
- **Deterministic merge & incremental KV sync**: `DesiredStateCompiler` merges
  (1) highest-priority matching `GnmiProfile` (optional), (2)
  `GnmiDeviceOverride`, and (3) gNMI `InterfaceSettings`, and triggers targeted
  single-device reconciliation (`reconcile_device/2`) to update only that
  device's KV key (and clean up any stale pool key on pool change) within
  seconds. Every mutation emits an OCSF `1008` audit record.
- **API-first endpoints** (shared with LiveView and registered in
  `NarrowScopes`):
  - `GET /api/devices/:uid/gnmi/collection`
  - `PUT /api/devices/:uid/gnmi/collection`
  - `DELETE /api/devices/:uid/gnmi/collection`
  - `PUT /api/devices/:uid/interfaces/:interface_uid/gnmi`
  - `POST /api/devices/:uid/interfaces/gnmi/bulk`

On **Device Details > Interfaces** and **Interface Details**, active gNMI
charts refresh every 10 seconds over the LiveView WebSocket. The default
window is **1h**. Select **15m**, **1h**, **6h**, or **24h** to change the
range without changing the collector's sampling interval.

The traffic charts show inbound and outbound bits per second. Utilization
compares that rate with the link speed in bits per second. **Errors & Discards**
shows interface and FCS errors per second and discards per second. Depending
on the available samples, you can also inspect MTU in bytes, RoCEv2 QoS
counters, and transceiver DOM readings.

## AI Fabric and GPU Cluster Capabilities (`otel-nv` Parity)

ServiceRadar matches and extends public hyperscaler gNMI collectors (such as
NVIDIA's `otel-nv` gNMI and `gnmidialout` receivers) for lossless Ethernet and
GPU fabric monitoring:

### Dial-Out (`gnmidialout` over `grpctunnel` + mTLS)

For leaf/spine switches behind NAT or strict egress firewalls, configure a
profile with `connection_mode: "dial_out_grpctunnel"` and enable the collector's
mTLS tunnel listener (`--dialout-listen-addr`). When a switch registers its
`tunnel_target_id`:

1. The collector authenticates the switch via mTLS client certificate.
2. It resolves `tunnel_target_id` against `serviceradar-gnmi-desired`.
3. It rejects registration with `accept: false` unless this replica holds
   the `block_for_key(device_uid)` lease in `gnmi_block_leases`. The switch
   must register with the lease owner. Each listener allows 1,024 pending
   sessions. Re-registering a target replaces its pending session before
   the listener checks the limit.
4. The switch must send the first frame within 10 seconds of opening the
   `Tunnel` RPC or the collector returns `DeadlineExceeded`. The collector
   checks the session tag, peer certificate, current target and lease again
   before starting the reverse gNMI `Subscribe` RPC.

The collector can restart `Subscribe` on a live tunnel after a profile update.
Changing the tunnel target ID or expected certificate identity requires fresh
registration. The expected identity is the nonblank `server_name` if set,
otherwise the tunnel target ID. Both dial-in and dial-out subscription
retries use exponential backoff with a base delay from 250 ms to 30 seconds
plus jitter.

### Preset Profiles and Telemetry Families

The **Routing Control Plane** preset (`routing_control_plane`) subscribes to
OpenConfig `ON_CHANGE` state transitions for BGP (`session-state`), IS-IS
(`adjacency-state`), OSPFv2 (`adjacency-state`), and BFD (`session-state`),
alongside sampled `gnmi.routing.bgp.*` prefix gauges (`prefixes_received`,
`prefixes_sent`) and cumulative UPDATE counters (`updates_received`, `updates_sent`).

Built-in presets cover **NVIDIA Spectrum-X / Cumulus Linux / NVOS**,
**Arista EOS**, **Nokia SR Linux**, and **SONiC**, supporting mixed `SAMPLE`
and `ON_CHANGE` subscriptions and profile-driven `metric_mappings` per target:

| Family | OpenConfig / Vendor Paths | Metrics / Signals | Unit & Type |
|---|---|---|---|
| **Interfaces** | `/interfaces/interface[name=*]/state/counters` | `gnmi.interface.in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors` | `By` / `1`, `Sum` cumulative `uint64` |
| **Interface State** | `/interfaces/interface[name=*]/state/{mtu,oper-status}` | `gnmi.interface.mtu` (`Gauge`, `By`); `oper-status` (`ON_CHANGE` -> OCSF `4001`) | `By` `Gauge` / OCSF event |
| **RoCEv2 / Lossless QoS** | `/qos/interfaces/interface[interface-id=*]/state` | `gnmi.qos.ecn_marked`, `pfc_rx`, `pfc_tx`, `cnp_rx`, `cnp_tx`, `queue_drops` (`Sum`, `1`); `buffer_watermark` (`Gauge`, `By`) | Attributes: `interface`, optional `queue` / `traffic_class` |
| **Optics / Transceiver DOM** | Component state, transceiver state and per-channel state under `/components/component[name=*]` | `gnmi.transceiver.tx_power`, `rx_power` (`dBm`); `temperature` (`Cel`); `voltage` (`V`); `pre_fec_ber` (`1`); `post_fec_uncorrectable` (`Sum`, `1`) | Attributes: `component` / `interface` |
| **Hardware Drop / WJH & BGP** | NVIDIA Cumulus/NVOS What Just Happened (WJH), `oper-status`, BGP `ON_CHANGE` | Reshaped into structured OCSF events (`4001` / `1008`) alongside time-series metrics | OCSF v1.7.0 protobuf |
| **Collector Self-Telemetry** | Internal runtime instrumentation | `gnmi.collector.active_sessions`, `publish_queue_depth`, `puback_latency_ns` (`Gauge`); `reconnects`, `dropped_points`, `gap_events` (`Sum`) | `1` / `ns` |

The collector's `optics_dom` preset is also part of `ai_fabric_full`.
It reads RX power, TX power and laser bias current
(`gnmi.transceiver.bias_current` in mA) per physical channel. It also
subscribes to upper and lower power thresholds and the upper module
temperature threshold. Threshold severity distinguishes warnings from
alarms. See [Optical and hardware health](./device-configuration.md#optical-and-hardware-health)
for interpreting margins.

The same preset collects transceiver identity (form factor, vendor, part
number and serial number). Under `gnmi.platform.*`, it reports component
inventory and parent relationships, fan speed, power supply input voltage
and output power, CPU utilization, and used and available memory.

### Why ServiceRadar vs. Standalone Go OTel Collectors (`otel-nv`)

- **Bounded, zero-alloc Rust hot path**: Dedicated per-core `LocalSet` workers
  with borrowed protobuf frame decoding and `rust/jetstream-push` avoid Go
  garbage-collection pauses and per-leaf map/string allocations on dense
  switch notifications.
- **JetStream-first edge durability**: `local-leaf` mirroring of
  `serviceradar-gnmi-desired` and local `KV_gnmi_block_leases` keep edge
  collection and HA failover running without ZooKeeper or direct database
  dependencies.
- **Native inventory and topology enrichment**: Targets reconcile directly
  against ServiceRadar's canonical DIRE inventory (NetBox, Armis, Proxmox,
  Netprobe DPI) without deploying a separate Nautobot enrichment processor.
- **Unified metrics + OCSF events + SRQL**: High-frequency counters and DOM/QoS
  gauges flow alongside OCSF lifecycle, WJH drop, and link-flap events into one
  SRQL and StarRocks/CNPG analytics plane.

## OCSF v1.7.0 and OpenTelemetry Alignment

ServiceRadar separates high-frequency numerical telemetry from structured
operational events while aligning both with OpenTelemetry and OCSF v1.7.0:

### OTel-Aligned Binary `MetricBatch`

The collector publishes interface, RoCEv2 QoS, optical, platform, BGP and
self-telemetry samples as binary `serviceradar.metric.v1.MetricBatch` payloads to:

```text
metrics.v1.b{block:03}.gnmi.<b64url(partition)>.<b64url(collector)>.<b64url(device)>
```

The collector also publishes the `gnmi.transceiver.*` subset of each batch
to `metrics.optical.dom`. Consumers listening on both subjects see those
readings twice. The telemetry writer acknowledges the gNMI copy on the DOM
subject and stores readings only from the validated partitioned batch.

- Counters use OTel `Sum` (cumulative monotonic, `uint64`, exact decimal
  `raw_value` preserved in metadata) and UCUM units (`"By"`, `"1"`).
- Instantaneous readings use `Gauge` with units such as `"dBm"`, `"mA"`,
  `"rpm"`, `"W"` and `"%"`. Text gauges for inventory use an empty unit.
- `rust/telemetry-writer` checks the block in the original NATS subject against
  the decoded device ID. It dead-letters batches on the wrong block
  (`gnmi_block_mismatch`) or on malformed or unversioned gNMI metric subjects
  (`invalid_gnmi_subject`).
- The writer decodes the subject's `partition`, `collector`, and `device` as
  UTF-8 and checks them against the payload. It enforces profile semantics and
  rejects reserved or duplicate fields, incorrect protobuf wire types for known
  fields, and wildcard (`*`) point attribute values. It stores accepted rows in
  `timeseries_metrics` with `metric_type = "gnmi"`.

### OCSF v1.7.0 Events

The collector sends one OTLP `common.v1.KeyValueList` protobuf per event
on **`events.ocsf.gnmi.v1`**. The Rust telemetry writer also handles the
partitioned form `events.v1.bNNN.ocsf.gnmi` (blocks `000` through `127`).
The writer uses `events.ocsf.gnmi` internally. Keep the existing publish
subjects and grants. Agent and plugin events use `events.ocsf.collector.v1`.

| Event Domain | OCSF Category & Class | `activity_id` / `type_uid` | `log_provider` |
|---|---|---|---|
| **Collector lifecycle, faults, gaps, and WJH drops** | System / Event Log Activity (`category_uid: 1`, `class_uid: 1008`) | `1` Synchronized (`100801`), `2` Fault, gap, or hardware drop (`100802`) | `gnmi-collector` |
| **`ON_CHANGE` link/BGP transitions** | Network Activity (`category_uid: 4`, `class_uid: 4001`) | `3` BGP session not established (`400103`), `4` Link down or absent (`400104`), `6` Other link state or established BGP session (`400106`) | `gnmi-collector` |
| **`ON_CHANGE` IS-IS, OSPF and BFD transitions** | Network Activity (`category_uid: 4`, `class_uid: 4001`) | `6` for IS-IS or BFD `UP` and OSPF `FULL` (`400106`), `3` for other states (`400103`) | `gnmi-collector` |
| **Passive DPI `gnmi.candidate` detections** | Network Activity (`category_uid: 4`, `class_uid: 4001`) | `99` Scan (`400199`) with IP + Port observables | `netprobe-dpi` |
| **Collector `Capabilities` probe results** | Application Activity / Scan Activity (`category_uid: 6`, `class_uid: 6007`) | `2` Supported (`600702`), `6` Unsupported or failed (`600706`) | `gnmi-capabilities` |

Each event includes a UUIDv7 `id`, millisecond `time`, `metadata.version`
(`1.7.0`), `device`, ordered `observables`, `log_name` and `log_provider`.
Event IDs increase in encoding order within each worker. The probe
responder has its own sequence. Use `time` for event chronology because the
UUID timestamp can advance ahead of event time when timestamps arrive out
of order or the per-millisecond counter rolls over.

Core continues to report passive DPI detections and probe transport errors
on its existing path.

### Interpret target assignment status

Core records each target assignment before publishing its desired state to
KV. New assignments start as `pending`. Reconciliation preserves `synced` for
an enabled assignment when the profile ID and revision, partition, endpoint,
server name, tunnel target ID and connection mode are unchanged.

The coordinator runs a durable pull consumer on the `events` stream filtered
to `events.ocsf.gnmi.v1`. It reads OCSF class `1008` lifecycle events in OTLP
`KeyValueList` protobuf or JSON and matches the pool ID and device UID.
JSON support here does not extend to the [telemetry writer](#upgrade-or-roll-back-a-gnmi-pool).

| Collector event | Assignment update |
| --- | --- |
| Subscription synchronized | Sets `sync_status` to `synced`, records the collector event time in `last_puback_at` and clears `redacted_error`. |
| Subscription setup or credential failure | Sets `sync_status` to `failed` and stores the recognized reason code in `redacted_error`. |
| Stream gap | Increments `gap_count` by one and preserves the status and error. |

Each accepted event sets `last_update_at` to the collector event time.
Core ignores older events and inactive assignments. At the same millisecond,
only a synchronization or failure on a pending assignment can update the row.

### Confirm event delivery

Set `GNMI_EVENTS_STREAM` (`--events-stream`, default `events`) to the local
JetStream stream that stores the events. If the deployment uses a domain,
supply `SERVICERADAR_GNMI_NATS_DOMAIN` (`--nats-domain`) for that store.
The collector sets `Nats-Expected-Stream` and the event UUID as `Nats-Msg-Id`.
It requires a PubAck with a positive sequence, the expected stream and any
configured domain. A duplicate acknowledgement with those fields confirms
that JetStream already stored the event.

Each worker queues up to 24 messages and waits for up to eight acknowledgements
at once. Each encoded event can use up to 64 KiB. A transient error permits
up to three total attempts with identical bytes and ID, one second per attempt
and four seconds overall including queue time. On refusal, a full queue or
exhausted retries, check the collector log and the local stream's availability,
capacity, subject binding and domain. The queue is in memory. Failed events
do not have a durable local retry log.

### Upgrade or roll back a gNMI pool

The gNMI event payload changes from JSON to protobuf on the same subjects.
The binary writer sends JSON on these routes to dead letter. Mixed versions
can lose scans or count them twice.

1. Pause scheduled and manual probes, including CLI probes. Stop all gNMI
   collector replicas and let outstanding publications finish. Check each
   replica's exit status and logs. If shutdown reports pending acknowledgements,
   verify delivery in JetStream before proceeding. A pool probe can return
   its report while its scan is still pending.
2. Keep the current writer running. Check every leaf and the hub. Wait for
   source or mirror lag to reach zero, then check that the writer has no
   pending or unacknowledged gNMI deliveries through the last published
   sequence. If a leaf is offline, restore it and verify the drain before
   continuing. Keep the streams and consumer positions intact.
3. Upgrade the Rust telemetry writer and Core while publishers are stopped.
   Start one matching collector, run a pool probe and confirm a single `6007`
   event for the target in SRQL. Check the collector log for delivery errors
   and the dead-letter stream for rejected events before resuming the pool.
4. To roll back, repeat steps 1 and 2 with the binary writer running.
   Restore the previous writer and Core, then start one matching older
   collector. Run a CLI probe (`--probe-capabilities`) to confirm a single
   `6007` event in SRQL (a pool probe on the previous release publishes both
   the collector scan and a second Core scan on a valid reply), and check
   the dead-letter stream for rejected events before resuming the pool.

## Capacity Forecasting and Real-Time Anomaly Detection

gNMI streams feed ServiceRadar's capacity and causal anomaly pipelines directly
without duplicating polling load on switches or Core:

- **Capacity forecasting**: Interface throughput and utilization forecasting
  consumes `metric_type = "gnmi"` interface counters alongside SNMP counters
  using slash-preserving interface names (`if_name`) without double-counting
  interfaces that report both sources.
- **Central JetStream anomaly scoring (`serviceradar-anomaly-scorer`)**: A
  horizontally scalable Rust service consumes `serviceradar.metric.v1.MetricBatch`
  payloads directly from the JetStream `metrics` stream filtered to
  `metrics.v1.b<block:03>.gnmi.>` under 128-block fenced leases
  (`KV_anomaly_scorer_leases`). It scores interface, QoS, and transceiver DOM
  series via `serviceradar-anomaly-engine` (robust statistics + CUSUM spike and
  drift detection, bounded series budgets, and periodic checkpoints) and
  publishes OCSF v1.7.0 Detection Findings as OTLP `KeyValueList` protobufs onto
  the `analytics_predictions` stream
  (`signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>`). Because
  scoring subscribes to JetStream directly, high-frequency gNMI streams never
  add hot-path query load to CNPG.

## Querying gNMI Data with SRQL

Query gNMI metrics from any SRQL search bar (the UI routes automatically to the
matching metrics explorer and provides clickable metric detail modals with
adaptive charts) using `in:gnmi_metrics` (which enforces `metric_type = "gnmi"`)
or `in:timeseries_metrics metric_type:gnmi`:

```srql
# Inbound octets rate for a single switch interface over the last hour
in:gnmi_metrics device_id:"sr:synthetic-router-01" metric_name:"gnmi.interface.in_octets" interface:"Ethernet1/1" time:last_1h bucket:1m agg:rate

# All live gNMI metrics across devices over the last 15 minutes
in:timeseries_metrics metric_type:gnmi time:last_15m sort:timestamp:desc

# Collector self-telemetry (puback_latency_ns, active_sessions, dropped_points, publish_queue_depth)
in:timeseries_metrics metric_name:"gnmi.collector.%" time:last_15m sort:timestamp:desc

# RoCEv2 ECN markings and PFC pause frames across a leaf fabric
in:gnmi_metrics metric_name:(gnmi.qos.ecn_marked,gnmi.qos.pfc_rx) time:last_30m bucket:1m agg:rate series:interface

# Transceiver Rx optical power (DOM) per component
in:gnmi_metrics device_id:"sr:synthetic-router-01" metric_name:"gnmi.transceiver.rx_power" time:last_6h bucket:5m agg:avg series:interface

# Collector-emitted OCSF events (link flaps, WJH drops, capability probes)
in:events log_provider:(gnmi-collector,gnmi-capabilities) time:last_24h sort:time:desc
```

### Interface Key Preservation and Rate Suppression

- **Slash-preserving interface keys**: Interface names such as `"Ethernet1/1"`
  and `"port/1"` are validated verbatim without trimming or splitting on `/`.
  `InterfaceLive.MetricsQuery` matches `tags.interface` directly against
  inventory `if_name` / `if_descr` without fabricating an `if_index` and without
  double-counting SNMP and gNMI rows for the same interface.
- See the [SRQL reference](./srql-language-reference.md#gnmi_metrics) for
  counter units and when SRQL suppresses rates.

## Performance and Synthetic Benchmark Honesty

To keep sizing claims verifiable, ServiceRadar distinguishes **short synthetic
loopback measurements** of the collector fast path from **staged multi-node
capacity validation** (defined in `openspec/changes/add-gnmi-collector/design.md`
Section 8 and `openspec/changes/add-gnmic-feature-parity/benchmarks.md`):

- **Measured short synthetic loopback result (collector + JetStream fast path)**:
  On a synthetic loopback run over portable TCP + TLS with `rust/jetstream-push`
  (`1` single OS thread / `LocalSet` core and `1` TCP NATS socket), the
  collector sustained **`2,048 devices x 48 ports = 98,304 pts/sec`** at
  **`473.5 ms` median latency**, **`73.5 B/pt`** wire density, **`0` late
  bursts**, and **`0` reorders**.
- **Scope boundary**: That measurement isolates the single-worker collector and
  JetStream publish fast path on loopback. It is **not** a substitute for
  full multi-node capacity validation across real `PubAck` replication,
  `rust/telemetry-writer`, StarRocks/CNPG storage commit, and concurrent SRQL
  dashboard queries.
- **Staged capacity validation**: Production sizing follows the 3-stage
  methodology in `design.md` Section 8: (1) devices per worker/collector, (2)
  collectors per JetStream cluster under replicated file storage, and (3)
  isolated writer + StarRocks/CNPG + SRQL query load over sustained 1-hour and
  24-hour soak windows.

## Related Documentation

- [Native Add-ons](./native-addons.md) -- Edge add-on approval, assignment, health gating, and rollback
- [Add-on Config Contracts](./addon-config-contracts.md) -- Schema contracts for first-party native add-ons
- [Data Pipeline](./data-pipeline.md) -- JetStream-first architecture and `rust/jetstream-push`
- [Credential Management](./credentials.md#gnmi) -- `gnmi` credentials and `CredentialBrokerGrant`
- [Edge Agent Onboarding](./edge-agent-onboarding.md) -- `srctl` enrollment for pools and leaves
- [SRQL Reference](./srql-language-reference.md#gnmi_metrics) -- `in:gnmi_metrics` filters and rate semantics
- [Service Port Map](./service-port-map.md) -- gNMI target and dial-out tunnel ports

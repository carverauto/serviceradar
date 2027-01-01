---
sidebar_position: 9
title: Native Add-ons
---

# Native Add-ons (Agent Feature Sets)

ServiceRadar agents gain optional capabilities through **native add-ons** - signed,
per-architecture binaries that operators select in Edge Ops and push down to chosen
agents. Add-ons are the native counterpart to [Wasm Plugins](./wasm-plugins.md): use
a Wasm plugin when the work fits the sandbox and host ABI, and use a native add-on
when a capability needs a real OS process (a sidecar daemon, a privileged
host-level collector, or another runtime that cannot fit inside Wasm).

This page is the operator and author overview for the add-on framework. Use it with
the first-party add-on runbooks:

- [Host Network Visibility](./netprobe.md) covers `serviceradar-netprobe`,
  including eBPF-backed process attribution and optional packet capture.
- [Workload Identity](./workload-identity.md) covers the standalone runtime
  metadata collector for Kubernetes, containerd, Docker, and Docker Compose hosts.
- [PowerDNS Telemetry](#powerdns-telemetry-add-on) covers `serviceradar-powerdns-addon`,
  including RPZ-hit DNS Activity events from PowerDNS Recursor protobuf logging.
- [gNMI Streaming Telemetry](./gnmi.md#edge-native-add-on-delivery-recommended) covers
  `serviceradar-gnmi-addon`, packaging `serviceradar-gnmi-collector` as an
  unprivileged edge add-on with health-gated upgrades and bounded lease handoff.
- [Edge NATS Leaf Migration Runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/nats-leaf-addon-migration-runbook.md)
  covers moving legacy `serviceradar-nats.service` hosts onto the
  `nats-leaf` native add-on (`serviceradar-nats-leaf-addon`).
- [Telemetry Display Contracts](./telemetry-display-contracts.md) covers the
  schema-driven log/event display contracts used by add-ons and plugins.

## Documentation map

Native add-on documentation is split by job-to-be-done:

| Need | Page | Primary UI |
| --- | --- | --- |
| Understand package delivery, approval, assignment, status, rollback, and authoring | This page | **Settings > Agents > Add-ons** |
| Roll out NetFlow-to-process attribution and host flow evidence | [Host Network Visibility](./netprobe.md) | **Observability > Attributed Flows** |
| Add pod, namespace, image, Docker, and Compose context to host evidence | [Workload Identity](./workload-identity.md) | Agent detail, flow details, attributed flows |
| Ingest PowerDNS RPZ policy hits as OCSF DNS Activity events | [PowerDNS Telemetry](#powerdns-telemetry-add-on) | Universal event search / SRQL `in:events` |
| Stream OpenConfig gNMI switch telemetry from edge collector pools | [gNMI Streaming Telemetry](./gnmi.md#edge-native-add-on-delivery-recommended) | **Settings > Networks > gNMI**, **Device Details > Interfaces** |
| Render add-on and plugin logs/events without producer-specific UI code | [Telemetry Display Contracts](./telemetry-display-contracts.md) | Event and log detail views |
| Roll the base `serviceradar-agent` binary | [Agent Release Management](./agent-release-management.md) | **Settings > Agents > Releases** |
| Configure NetFlow exporters and understand central flow ingest | [NetFlow Ingest Guide](./netflow.md) | **Observability > NetFlows** |

Keep these paths separate during operations. Agent releases update the base runtime;
native add-on packages update optional feature services that the base agent installs
and reports.

## Why native add-ons

The base `serviceradar-agent` package stays small and ships only the core agent.
Every optional capability is a separately built, signed add-on that stays dormant
until an operator selects it:

- **Selectable.** Operators choose which agents (or cohorts) run which add-ons in the
  Edge Ops UI - no rebuild, no redeploy of the base agent.
- **Signed.** Add-on OCI bundles are Cosign-signed with the release key, and
  each per-architecture pushed artifact carries an ed25519 signature from the agent
  release key; the agent verifies before activation. The Cosign signature carries
  its transparency-log receipt from ServiceRadar's Rekor log, which ServiceRadar verifies offline at import
  and records on the package as `transparency_receipt` (`verified`, or
  `absent_allowlisted` for an add-on published before receipts were introduced).
  Agents on macOS and Windows refuse a pushed add-on without a signed artifact, and
  an `agent-sidecar` add-on that declares CPU, memory or task limits, because they
  cannot apply those limits. The add-on status gives the reason.
- **Out-of-process by default.** The `agent-sidecar` model runs add-ons as
  [HashiCorp `go-plugin`](https://github.com/hashicorp/go-plugin) subprocesses
  (gRPC over a Unix-domain socket with AutoMTLS). The base agent never imports an
  add-on's code - isolation is CI-enforced - so an add-on crash cannot take down the
  agent.
- **Polyglot.** Add-ons can be written in Go or Rust; both speak the same gRPC
  contract to the agent's plugin client.

## Delivery and supervision models

Bundle import rejects a YAML manifest if decoding exceeds the heap limit,
takes longer than 15 seconds or produces more than 1 MiB of decoded data.

An add-on declares two axes in its manifest. Together they tell the agent how to
obtain and run it:

**Delivery** - how the artifact reaches the host:

- `compiled-in` - capability already in the base agent; the assignment is just a
  config toggle (reserved for legacy/coupled capabilities such as remote-access).
- `pushed-artifact` - a signed per-arch tarball delivered over the existing
  runtime-push rail, staged and activated by the agent.
- `os-package` - a deb/rpm that depends on `serviceradar-agent` and is dormant until
  selected.

These are the manifest spellings. Agent assignments, including the `delivery` field
in an agent's local `addons.local.json`, use `compiled_in`, `pushed_artifact` and
`os_package` (omitting `delivery` defaults to `pushed_artifact`, so a local
`binary_path` override on macOS or Windows needs `"delivery": "os_package"`).
Agents on macOS and Windows refuse any other value.

**Supervision** - how the capability runs on the host:

- `config-toggle` - flip a flag on an in-agent capability.
- `agent-sidecar` - supervised `go-plugin` subprocess (health checks, restart
  backoff, circuit breaker).
- `systemd-service` / `systemd-timer` - a long-running unit or a scheduled job that
  spools results for ingest.
- `ephemeral-helper` - a short-lived one-shot process.

The reference `sample` add-on is `pushed-artifact` / `agent-sidecar`.

Privileged host collectors should use the long-term systemd model. They run as
separate units under `serviceradar.slice`, optionally participate in a
`serviceradar-agent.target` or `PartOf=serviceradar-agent.service` lifecycle, and
report health/status through the agent. They are not child processes of the base
agent. This keeps privileges, restart policy, and cgroup accounting isolated while
still giving the UI one owner for desired-state drift.

## First-party add-ons

ServiceRadar currently ships these native add-ons:

| Add-on | Binary / unit | Primary capability | Typical target |
| --- | --- | --- | --- |
| `netprobe` | `serviceradar-netprobe.service` | Host network visibility and NetFlow-to-process attribution. Policy is [Visibility Profiles](./visibility-profiles.md). | Linux hosts and Kubernetes worker-node agents |
| `workload-identity` | `serviceradar-workload-identity.service` | Container, pod, namespace, image, and runtime metadata | Kubernetes workers, Docker hosts, and Docker Compose hosts |
| `powerdns` | `serviceradar-powerdns-addon` | PowerDNS Recursor protobuf ingest and RPZ-to-OCSF DNS Activity mapping | DNS resolver hosts running ServiceRadar Agent |
| `webhook` | `serviceradar-webhook-addon` | [Receive signed GitHub webhooks](https://github.com/carverauto/serviceradar/blob/staging/docs/github-webhook-ingestion.md#agent-placement) through the [record relay](./data-pipeline.md#native-add-on-record-relay) | Linux agents behind a local HTTPS proxy |
| `nats-leaf` | `serviceradar-nats-leaf-addon` | Managed edge NATS leaf with persistent JetStream buffering, desired-state mirrors, fenced HA leases, and mTLS upstream connectivity (replaces the retired `serviceradar-nats` OS package; see the [migration runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/nats-leaf-addon-migration-runbook.md)) | Linux edge sites running `serviceradar-agent` |
| [`ncm`](https://github.com/carverauto/serviceradar/blob/staging/addons/ncm-chasm/README.md) | `serviceradar-ncm-chasm` | Network configuration backups, diagnostics, command scripts, and Junos restores | Linux agents with SSH access to network devices |

Native add-ons are assigned from **Settings > Agents > Add-ons**, not from the base
agent release page. The base agent release catalog only rolls the `serviceradar-agent`
runtime. Add-on packages have their own package state, approval, version, artifact
digest, and target assignment lifecycle.

When first-party native add-on sync is enabled, ServiceRadar checks the primary
release index using the shared [background catalog sync policy](./wasm-plugins.md#sync).
Verified first-party packages covered by deployment trust policy are approved
automatically. Helm is not an add-on catalog
allowlist, and importing or approving a package does not immediately change any
agent. Existing managed assignments and profiles track the newest approved compatible
package through a health-gated rollout. Explicit pins and non-first-party packages
remain manual.

Sync never moves a package backwards. Release order follows strict SemVer, so an
older release cannot replace or re-stamp an add-on that a newer release already
supplied; identical content from an older release is skipped without changing the
row, and differing content is reported as a conflict.

A staged first-party package is approved automatically in two independent cases: its
add-on id is on the deployment allowlist, or an enabled **Track latest approved**
profile that is not version-pinned has a capability ceiling that covers every
capability the package requests. Each profile is judged on its own ceiling; earlier
package approvals and other profiles never widen it. A request beyond the ceiling
stays staged for review. Automatic approval also enforces the
[device review rules](#device-access).

This boundary is deliberate:

- **Import and approval** answer whether an immutable package digest is trusted and
  eligible for use.
- **Assignment policy** answers whether a source is pinned or tracks the latest
  approved package.
- **Rollout** delivers a candidate to canaries and bounded batches, then promotes
  the authoritative assignment only after fresh candidate-version health evidence.

### Additional trusted catalogs

Configure only publishers you trust. ServiceRadar treats their verified packages
as first-party imports under the approval rules above. Each scheduled sync checks
these catalogs even when the primary release is already current. It selects the
newest import-ready release from each source independently, without filling gaps
from older releases. Check web-ng logs by source name for discovery and import
failures. A reported discovery error leaves the other sources running and does
not trigger a separate retry.

Set `webNg.nativeAddonImport.extraSources` in Helm to a list of sources. For
credentials, set `extraSourcesSecret` in the same section to an existing Secret
containing the JSON array under `extraSourcesSecretKey` (default `sources.json`).
The Secret takes precedence over the inline list. Both supply web-ng's
`SERVICERADAR_NATIVE_ADDON_EXTRA_SOURCES_JSON`. To append another array from
a file already mounted in web-ng, set `extraSourcesFile`
(`SERVICERADAR_NATIVE_ADDON_EXTRA_SOURCES_FILE`).

Give each source a unique `name` and an explicit `type`. All entries sharing a
name are ignored. Choose the matching location field below.

| Type | Location | Index |
| --- | --- | --- |
| `github` | `repo_url`, such as `https://github.com/example/addons` | Recent release assets named `serviceradar-native-addon-index.json` unless overridden by `index_asset_name` |
| `https` | `index_url` | Public HTTPS JSON index. Each redirect is validated and the bearer token is sent only to the original host. |
| `oci` | `oci_ref`, such as `registry.example.com/addons/index:latest` | Cosign-verified index manifest with an `application/vnd.serviceradar.native-addon.index.v1+json` layer |

GitHub and HTTPS sources accept a `token`, an environment variable name in
`token_env`, or a mounted `token_file`. For a different OCI registry, set
`oci_registry` to its host on the source. Supply Docker credentials with
`registry_docker_config_json`, `registry_docker_config_env` (variable name), or
`registry_docker_config_file`. Override the inherited Cosign key with
`cosign_public_key` or `cosign_public_key_file`. These overrides leave Rekor
receipt checks and agent-release Ed25519 artifact verification in place.

### Kubernetes agent boundary

Do not run native add-on packages on the in-cluster `k8s-agent`. That agent exists
for Kubernetes integration work inside the demo or cluster deployment, where the pod
filesystem and security context are not suitable for host-level add-on activation,
systemd units, scanner state directories, or local sidecar process ownership.

Deploy host add-ons on agents installed on the hosts that own the capability:

- Run `netprobe` and `workload-identity` on Kubernetes worker-node agents, not on
  the in-cluster `k8s-agent` pod.
- Run Bumblebee exposure scanning on approved workstation, server, or developer
  endpoint agents that can own the scanner state directory and timer.
- Run `powerdns` on DNS resolver hosts where PowerDNS Recursor can connect to the
  add-on's localhost listener.

If the control plane compiles disabled host capability profiles or add-on
assignments for `k8s-agent`, the agent acknowledges and skips those local write and
activation paths. This prevents read-only pod filesystem failures from blocking the
agent's config-version update. Treat such skips as a targeting signal: move the
assignment to the host agent that should actually run the capability.

## PowerDNS telemetry add-on

The `powerdns` add-on is a Rust `agent-sidecar` that runs next to
`serviceradar-agent` on DNS resolver hosts. PowerDNS Recursor connects to the add-on's
localhost TCP listener and streams protobuf messages using PowerDNS' two-byte frame:
`[uint16 big-endian length][PBDNSMessage]`. The add-on decodes the vendored
PowerDNS `dnsmessage.proto`, defaults to RPZ/policy-hit filtering, maps accepted
records to OCSF 1.8.0 DNS Activity (`class_uid=4003`), and emits those events through
the generic `native-telemetry:v1` add-on stream.

The agent spools those batches as `serviceradar.telemetry.batch` edge records
and holds them while it has no grant for that contract
([Data Pipeline](./data-pipeline.md#durable-edge-record-pipeline) describes the
contract). The agent's edge-record spool always runs, and core issues the
`serviceradar.telemetry.batch` grant to every agent whose partition has a row,
with no per-add-on or per-producer opt-in. This path avoids exposing the
cluster OTEL collector to DNS hosts. The edge record carries the authenticated
agent identity and network scope; core overwrites any add-on-supplied
`metadata.service_radar` values with that trusted identity before routing the
event. `ServiceRadar.Edge.Projectors.TelemetryBatch` owns the routing rules.

Native add-ons that produce scalar metrics use the same telemetry stream with the
ServiceRadar metric payload kind. The in-repo Go and Rust native add-on SDKs expose
helpers that wrap an encoded `serviceradar.metric.v1.MetricBatch`. Core
republishes that payload onto `metrics.timeseries.>` without converting it
through JSON. Raw OTLP telemetry remains on the OTLP payload kinds.

### PowerDNS Recursor config

For Recursor releases with Lua protobuf logging, configure a localhost receiver with
response logging enabled:

```lua
protobufServer("127.0.0.1:6000", { logResponses = true, taggedOnly = false })
```

For Recursor 5.1.0 and newer YAML configuration, use the equivalent
`logging.protobuf_servers` entry with `logResponses=true` and `taggedOnly=false`.
Keep the add-on's `rpz_only` config at its default `true`; that is the source-side
volume control for ServiceRadar because the add-on drops non-policy responses before
emitting telemetry. Use `taggedOnly=true` only when the deployment owns and has
verified a separate Recursor tagging path, because RPZ verdicts are not guaranteed
to appear on the protobuf stream otherwise.

The add-on health check allows 60 seconds for Recursor to connect after startup or
reconfiguration, then reports `degraded` while no protobuf producer is connected.
Treat that diagnostic as configuration drift on the resolver: the ServiceRadar
assignment owns the receiver settings, but the deployment's PowerDNS configuration
management must durably own `logging.protobuf_servers` and restart or reload Recursor
when that setting changes.

Use `setProtobufMasks()` when client-IP anonymization is required by the deployment.
`outgoingProtobufServer` is not needed for RPZ hit logging because the policy verdict
is present on the client-facing response stream.

### Event shape and SRQL

PowerDNS RPZ records are stored as OCSF DNS Activity events in `ocsf_events`. Search
them through the generic events entity:

```text
in:events class_uid:4003 time:last_24h sort:time:desc
in:events class_uid:4003 severity_id:3 time:last_1h
```

The add-on maps RPZ fields into first-class OCSF Security Control attributes:
`action_id`, `disposition_id`, and `firewall_rule`. PowerDNS source-only fields such
as server identity, device ID/name, message ID, newly observed domain, and requestor
ID are preserved under `unmapped`; unbounded raw protobuf payloads are not stored by
default.

If profiling shows CTI dashboards over DNS domains, client IPs, policy names, or
actions cannot be served from the generic JSONB event store at observed volume,
promote the v1 write model without changing the add-on contract: add generated and
indexed columns plus DNS continuous aggregates on `ocsf_events`, or create a
dedicated `ocsf_dns_activity` hypertable following the existing
`ocsf_network_activity` pattern. A dedicated `dns_events` SRQL entity should be added
with that promotion; until then, use `in:events class_uid:4003`.

## On-host layout

Pushed-artifact add-ons are downloaded into a staging tree under the agent runtime
root. That tree is writable by the non-root agent. It is not where a
systemd-supervised add-on executes.

```text
/var/lib/serviceradar/agent/addons/
  workload-identity/
    versions/<version>/
      artifact.tar.gz
    current -> versions/<version>
    state/
      workload-identity.json
  anomaly/
    versions/<version>/
      serviceradar-anomaly-addon
    current -> versions/<version>
    state/
      checkpoint.json
```

`state/` sits beside `versions/` and `current`, so an upgrade or rollback does not
remove it. The `nats-leaf` add-on keeps its version-independent JetStream store at
`/var/lib/serviceradar/addons/nats-leaf/jetstream` (declared in `state_dirs`,
mode `0750`, owned by `serviceradar:serviceradar`), and materializes rendered
config, mTLS keys, and optional `.creds` into a private mode-`0700` runtime
directory as mode-`0600` files removed on shutdown. For an agent-sidecar add-on the agent creates it (mode `0700`, owned by
the agent user the sidecar also runs as) before every spawn and passes its path as
`SERVICERADAR_ADDON_STATE_DIR`. The anomaly add-on writes its re-warm checkpoint
there by default; an operator only sets `checkpoint_path` to move it somewhere else.
Systemd units that take an assignment config file read it from that state directory
(workload-identity, Bumblebee, and endpoint inventory). A configuration-only change
does not rewrite the privileged executable or the bundled unit files. netprobe's
bootstrap file remains `/etc/serviceradar/sidecars/netprobe.json`.

Systemd-supervised add-ons execute only from the root-owned tree the privileged
updater materializes after it verifies the signed artifact itself:

```text
/usr/lib/serviceradar/addons/
  netprobe/
    versions/<version>/
      serviceradar-netprobe
      serviceradar-netprobe.service
      netprobe_ebpf.o
    current -> versions/<version>
  workload-identity/
    versions/<version>/
      serviceradar-workload-identity
      serviceradar-workload-identity.service
    current -> versions/<version>
```

The updater applies declared file capabilities to that binary, switches the
privileged `current` link, and installs unit files from that tree. A unit that would
execute from the agent-writable staging tree is rejected. Do not edit either tree by
hand; the next reconciliation overwrites manual edits.

Every unit in a bundle must be named `serviceradar-<name>.service` or
`serviceradar-<name>.timer`, where `<name>` starts with a lowercase letter or
digit and uses lowercase letters, digits, `-` and `_`. The updater refuses a
bundle with any other unit name, and it stops or removes only units it
installed.

## Operator quick start

Use this path for a normal first-party deployment:

1. Confirm the base agents are new enough to install and report the package's
   supervision model.
2. Assign the approved package to an agent or profile. Verified first-party packages
   default to **Track latest approved**; choose **Manual pin** only when the source
   must stay on that exact version.
3. Set the canary count, batch size, maximum parallel targets, soak time, and health
   timeout. Capability grants form a ceiling: a later package that asks for more
   privilege is blocked instead of silently expanding access.
4. Publish future signed ServiceRadar releases normally. Catalog sync imports packages
   and applies the automatic approval policy. Managed sources roll out eligible packages
   without per-agent clicks, subject to [device review](#device-access).
5. Watch **Add-on Fleet** only when a rollout pauses or a row is classified as
   **Action required**. Healthy, updating, unavailable, expected-inactive, and
   observed-only rows are separate states and are not all treated as failures.
6. For a systemd-backed add-on, use `systemctl` only when the fleet evidence calls
   for host-level diagnosis.

For a third-party package, approval and the initial version selection remain
explicit. Approval makes a signed digest eligible; it does not opt a source into
automatic updates. An operator can subsequently enable **Track latest approved**
for that source. Automatic candidates remain bound to the same package origin and
capability ceiling.

The base **Agent Releases** page should show only base `serviceradar-agent` releases.
If add-on packages appear there, that is a catalog/UI bug: add-ons belong in the
add-on catalog so operators do not lose sight of base-agent runtime releases.

## Release readiness checklist

Before calling an add-on release ready, verify all of these:

- The add-on manifest version changed when the binary, schema, unit file, privileges,
  or runtime behavior changed.
- The package was built for every supported `os/arch` pair and includes its systemd
  unit, config schema, helper files, and eBPF object files when applicable.
- The release workflow produced signed artifacts, a published discovery index, OCI
  digest metadata, and package verification status.
- The base agent release supports the add-on supervision model in the manifest.
- A canary assignment installs the package, switches the active `current` link in
  [On-host layout](#on-host-layout), restarts the unit, and reports fresh status.
- The agent detail page shows no assignment drift, stale status, unsupported
  architecture, or unhealthy observed service.
- The add-on's expected telemetry appears through SRQL and the relevant UI surface.

For `netprobe`, that means fresh `in:addon_statuses addon_id:netprobe` rows and
recent `in:attributed_flows` rows. For `workload-identity`, that means fresh
`in:addon_statuses addon_id:workload-identity` rows plus pod/container metadata in
flow details or workload inventory where runtime metadata is available.

## Which add-on to deploy

Deploy add-ons independently. They complement each other, but neither one should be a
hard runtime dependency of the other:

| Need | Add-on | Notes |
| --- | --- | --- |
| Detect short-term sysmon or SNMP metric spikes on the host that collects them | `anomaly` | Consumes local `metric-feed:v1`; default assignment params subscribe to `sysmon` and `snmp` only. |
| Attribute NetFlow rows to local host processes | `netprobe` | See [Host Network Visibility](./netprobe.md) for capture options. |
| Show pod, namespace, container name, image, and Compose labels | `workload-identity` | Uses node-local CRI or Docker metadata. |
| Enrich attributed flows with workload context | Both | Core joins NetFlow, process attribution, and workload identity upstream. |
| Inventory containers without host flow capture | `workload-identity` only | Useful for asset inventory and future workload-level search. |
| Capture host flow evidence without container metadata | `netprobe` only | Useful on bare-metal or VM hosts where process context is sufficient. |

## Reference consumer coordination

The native add-on framework intentionally landed before every historical optional
capability was fully migrated. Keep these boundaries in mind when planning or
reviewing follow-up changes:

| Capability | Current add-on contract | Coordination notes |
| --- | --- | --- |
| Edge anomaly detection | `pushed-artifact` with `agent-sidecar` supervision and `metric-feed:v1` input | Assign only to agents that collect sysmon or SNMP. The add-on defaults to `metric_feed.sources=["sysmon","snmp"]`; ICMP/timeseries feeds are opt-in. Capacity shed is reported as OCSF Event Log Activity with `status_code=anomaly_capacity_shed`, not as an anomaly verdict. |
| Bumblebee exposure scanning | `pushed-artifact` or `os-package` with `systemd-timer` supervision | Keep the timer and spool model. The scanner should remain root-owned and dormant until assigned; the non-root agent should ingest bounded spool output only when an approved `AddonAssignment` enables the package. |
| Host Network Visibility / netprobe | `pushed-artifact` with `systemd-service` supervision | Keep netprobe out of the base agent package. Its manifest declares Linux platform support, required file capabilities, systemd unit metadata, and eBPF/runtime files. Activation follows [On-host layout](#on-host-layout). The agent reports drift through `addon_statuses`. |
| Remote access | `compiled-in` with `config-toggle`; RDP adapter is the separate `rdp` `pushed-artifact` / `ephemeral-helper` add-on | Remote access stays compiled in because the control-stream, HMAC, and session-recorder paths remain tightly coupled to the base agent. The per-session RDP helper ships through the native add-on pipeline, keeping the base-agent package boundary explicit. |

These migration notes are coordination guardrails, not permission to bypass the
framework. New native capabilities should default to out-of-process add-ons unless
they are tightly coupled to the base agent like current remote-access.

## Package format

Each add-on's manifest package lives under `addons/<id>/`:

- `addon.yaml` - the manifest (identity, delivery/supervision, capabilities,
  `requires`, `exec`, `config_schema` pointer). Mirrors `plugin.yaml`.
- `config.schema.json` - JSON Schema (draft 2020-12) for operator config; the control
  plane validates `AddonAssignment.params` against it before persisting.
- `signal_schemas` entries in `addon.yaml` - required when the add-on emits logs or
  events. Each entry references a payload JSON Schema and a display contract JSON file
  stored in the package bundle. See
  [Telemetry Display Contracts](./telemetry-display-contracts.md).
- `BUILD.bazel`, `README.md`.

Implementation sources live elsewhere (`go/cmd/serviceradar-<id>-addon/` for Go,
`rust/` for Rust). See [`addons/sample-addon/README.md`](https://github.com/carverauto/serviceradar/blob/main/addons/sample-addon/README.md)
for the worked example.

## Capability and approval model

Like Wasm plugins, add-ons declare `capabilities` in the manifest, and an operator
approves a package before it can be assigned. On approval the operator may narrow the
granted set via `approved_capabilities`. The control plane sends the approved
subset when the list is nonempty. An empty list falls back to manifest capabilities
subject to the [record relay approval rule](./data-pipeline.md#native-add-on-record-relay).
Confirm the capabilities and the
delivery/supervision model during review, especially for add-ons that run as a
privileged sidecar or apply OS capabilities.

### Device access

Declare host device access in `requires.devices` as a list of unique absolute
paths. Device requests require systemd service or timer supervision and an agent
reporting `addon_devices`. If an upgraded OS package adds updater support,
reconnect the agent so the control plane refreshes that capability.

The updater enforces the host allowlist on the service, including the backing
service of a timer. TPM access via `/dev/tpmrm0` requires the host's `tss` group.
PC/SC access via `/run/pcscd/pcscd.comm` adds the `pcscd` supplementary group
when it exists and adds no device-node permission. The updater refuses paths
outside the allowlist.

Review the requested paths beside the package approval controls. Automatic
approval by add-on ID can carry forward only devices declared by the newest
other approved package. A tracking profile uses its current approved package as
the device baseline for automatic approval and rollout. A candidate that expands
the baseline is held with the rollout reason `device_review_required` even when it
fits the capability ceiling.
An in-place rebuild that adds devices requires explicit approval. To deploy
expanded access, approve the package and select it manually for the assignment.
A required add-on delivered without an assignment uses the most recently approved
eligible package that declares no devices. A package that declares any needs an
explicit assignment.

## Operator workflow in Edge Ops

Use **Settings > Agents > Add-ons** to review and target native add-ons:

1. Open a staged add-on package and review the manifest identity, declared
   capabilities, delivery and supervision model, supported artifacts, verification
   result, release tag, OCI reference, digest, and any `signal_schemas` display
   contracts for emitted logs or events.
2. Approve the package only after narrowing the granted capabilities to the minimum
   set needed. Denied or revoked packages are not assignable.
3. Target an approved add-on to a single agent or to a cohort. The cohort selector
   supports the current connected cohort and a custom list of agent IDs. The
   compatibility preview shows selected, compatible, unsupported, and unresolved
   targets before the assignment is created. Unsupported architectures are skipped.
   Do not target in-cluster `k8s-agent` identities for host-level native add-ons.
4. Check the agent detail page after rollout. The **Add-on Drift** card reconciles
   assigned, installed, and active state, and calls out assigned-but-not-installed,
   assigned-but-not-active, unhealthy, unassigned observed add-ons, and architecture
   unsupported drift.

For systemd-backed host add-ons, also check the local host:

```bash
sudo systemctl status serviceradar-netprobe.service
sudo systemctl status serviceradar-workload-identity.service
sudo systemctl status serviceradar.slice
sudo journalctl -u serviceradar-netprobe.service -n 100 --no-pager
sudo journalctl -u serviceradar-workload-identity.service -n 100 --no-pager
```

The expected ownership model is separate units under the ServiceRadar slice. Add-ons
should not run as privileged child processes of `serviceradar-agent`; the agent owns
desired state and status reporting, while systemd owns restart policy, hardening, and
cgroup accounting.

When creating an agent onboarding package in **Settings > Edge Ops > Onboarding**,
select an **Initial Feature Set** to preassign approved add-ons to the generated
agent identity. The new agent receives those add-on assignments when it enrolls and
fetches its first compiled configuration.

## Release and package workflow

Add-on packages are versioned independently from the base agent release. A ServiceRadar
release may include one base agent version and multiple native add-on package
versions. The expected release path is:

1. Update the add-on manifest under `addons/<id>/addon.yaml` and the implementation
   version in the source package.
2. Build signed per-platform add-on bundles through `build/native_addons/`.
3. Include payload schemas and display contracts for every emitted log or event in
   the bundle and list them in `signal_schemas`.
4. Publish the add-on discovery index and artifact metadata with the release.
5. Sync the package into ServiceRadar. Packages that qualify for automatic approval
   must also satisfy the [device review rules](#device-access).
6. Assign the approved package to agents or profiles and select **Track latest
   approved** or **Manual pin**. First-party assignments default to tracking.
7. For a tracking source, let the rollout coordinator canary, health-gate, batch,
   and promote newer approved packages. Approval alone never rewrites the stable
   package selection.

For per-platform signing, `build/native_addons/publish_addon.sh` uses the
[artifact signature tool](https://github.com/carverauto/serviceradar/blob/staging/build/native_addons/addon_artifact_signature_tool.go).
To use OpenBao Transit, set `SERVICERADAR_AGENT_RELEASE_TRANSIT_KEY` to the
Ed25519 key name and supply `BAO_ADDR` and `BAO_TOKEN` to the publisher.
Before publishing, unset `SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY` for the
tool's `public-key` lookup and compare the result with the release key trusted
by deployed agents. Leave the Transit key unset to continue signing with
`SERVICERADAR_AGENT_RELEASE_PRIVATE_KEY`.

Every change to an add-on payload, config schema, manifest requirements, systemd unit,
or runtime behavior must bump that add-on's manifest version. The release build has a
native add-on version-bump gate so new binaries do not silently publish under an old
package version. Treat a failed gate as a release hygiene problem, not as a test to
skip.

Do not use **Settings > Agents > Releases** for add-on rollout decisions. That page is
for `serviceradar-agent` releases. Add-on packages belong in the add-on catalog so the
UI can keep base-agent upgrades, add-on approval, and add-on targeting separate.

## Runtime ownership model

The long-term host shape is one ServiceRadar slice with separate units:

```text
serviceradar.slice
  serviceradar-agent.service
  serviceradar-netprobe.service
  serviceradar-workload-identity.service
```

The base agent should not become a privileged process supervisor. It owns desired
state, artifact verification, configuration delivery, and reported status. Systemd
owns restart policy, hardening, privileges, and cgroup accounting for privileged
collectors.

For operators this means:

- `systemctl status serviceradar-agent.service` shows the base agent.
- `systemctl status serviceradar-netprobe.service` shows Host Network Visibility.
- `systemctl status serviceradar-workload-identity.service` shows Workload Identity.
- ServiceRadar UI reconciles assignment, installed state, active state, and drift.

## SDKs and authoring

The Go SDK (`go/pkg/addon`) wraps the `go-plugin` server boilerplate - handshake,
gRPC serving over the UDS, AutoMTLS, health, config decode from the typed assignment,
and result submission. The gRPC contract lives in `proto/agent/addon/v1/`. The Rust
SDK (`rust/addon-sdk`) provides the equivalent helper - go-plugin handshake, AutoMTLS,
and gRPC serving over the UDS - proven by the `rust-sample` reference add-on; the
documented contract in `proto/agent/addon/v1/` remains the source of truth for Rust
interop.

Native add-ons that produce scan diagnostics or other scheduled
datasets should declare package-owned `producer_schedules` in `addon.yaml` instead
of requiring core code changes. The Go SDK exposes `ProducerScheduleContract`,
`NewProducerScheduleContract`, and the `CapabilityProducerScheduleV1` constants so
authors can construct the same manifest shape used by Wasm plugins. ServiceRadar
persists the contract, renders schedule settings from it, stores operator cadence
and credential choices, and records status against the generic schedule state.

Wasm producers dispatch through `plugin.run_action`. Native add-on producers
dispatch through `addon.run_command`. Both paths use the same control-plane
schedule state and the same edge boundary: core/web-ng sends the command over
agent commandbus to agent-gateway, agent-gateway forwards it to the selected
agent, and the agent invokes the local add-on over the add-on gRPC protocol.
Add-ons remain responsible for provider-specific download, validation, and
normalization, and they never receive direct access to web-ng, core-elx, or NATS
JetStream object storage.

### Author checklist

Mirror the Wasm plugin author flow:

1. **Scaffold** `addons/<id>/` - copy `addons/sample-addon/` and edit `addon.yaml`
   (`id`, `version`, `delivery`, `supervision`, `language`, `capabilities`,
   `requires`, `exec`) and `config.schema.json`.
2. **Implement** the add-on service against the Go SDK (`go/pkg/addon`) or the Rust
   contract, using the gRPC service in `proto/agent/addon/v1/`. Put sources in
   `go/cmd/serviceradar-<id>-addon/` (or under `rust/`).
3. **Validate the manifest** against the add-on manifest schema and validate
   `config.schema.json` is a supported JSON-Schema subset.
4. **Enroll in the build** - add an entry to `build/native_addons/addon_inventory.bzl`
   so the release build cross-compiles, bundles, signs, and indexes your add-on per
   `(os, arch)` without bespoke release wiring.
5. **Verify locally** - build the binary and run the agent's add-on tests
   (`go test ./go/pkg/agent/addon/...`); confirm `addon.yaml` `requires` and
   `app_protocol_version` match the agent's plugin client.
6. **Publish & approve** - the signed bundle and discovery index ship with the
   release; import/approve the `AddonPackage` in Edge Ops, narrowing
   `approved_capabilities` as needed.
7. **Assign** - create an `AddonAssignment` for the target agent or cohort with
   validated `params`; the control plane compiles it into the agent config push and
   the agent supervises it.

### Stopping an add-on

The agent stops an `agent-sidecar` add-on when the agent itself stops and when the
add-on is removed, upgraded, or restarted. It asks first: it sends go-plugin's
Shutdown call, which the Go SDK serves, and SIGTERM otherwise, on which the Rust SDK
stops. It then waits for the process to end and kills it 8 seconds after the
request. A replacement starts only after the old process has ended, because both
use the same state directory.

In the Rust SDK, SIGTERM calls `Addon::shutdown()`; after it returns, closing the
gRPC server may take up to 2 more seconds. Save there what the add-on still holds,
within about 5 seconds, and close or abort long-lived stream tasks so that
in-flight RPCs do not hold the server open. Windows has no SIGTERM: an add-on that
does not take the Shutdown call is killed there at once.

## Lifecycle

1. The release workflow builds a signed, per-architecture bundle and discovery
   index.
2. Catalog sync imports the immutable digest and applies package trust policy.
3. An assignment or profile selects **Manual pin** or **Track latest approved**.
4. A newer eligible package creates a persisted rollout. The stable package remains
   authoritative while per-target candidate overrides advance through canary and
   bounded batches.
5. The agent fetches, verifies, activates, supervises, and reports the exact candidate
   version.
6. Fresh post-advance evidence must pass the configured health gate and soak. Success
   promotes the source; failure removes the candidate override, restores the prior
   desired state, pauses the rollout, and blocks immediate retriggering.

## Fleet-scale targeting

Add-on targeting should be derived from control-plane inventory, settings, and cohort
selection. Do not maintain a static Helm value for every agent in a production fleet.
That pattern is acceptable only for short-lived demos and becomes unmanageable at
thousands of agents.

For large deployments:

- Use cohort assignment in **Settings > Agents > Add-ons** for broad rollout.
- Keep host capability and platform compatibility in the package manifest.
- For the `anomaly` add-on, start with the default broad profile only when most
  matched agents collect sysmon or SNMP. Otherwise narrow the SRQL target to the
  metric-owning host agents and keep `metric_feed.sources` to `sysmon` and `snmp`
  unless ICMP/timeseries anomaly detection is intentionally enabled.
- Let the control plane compile desired add-on state into the agent config pushed
  through the gateway command/config path.
- Treat Helm values as deployment defaults and bootstrap configuration, not as the
  source of truth for per-agent add-on state.
- Track unsupported architectures, failed downloads, inactive services, and
  assignment drift in the add-on drift/status views.

### Profile target limit

Each add-on profile has a **max targets** setting (default 10,000): the most
agents its SRQL target query may select. Reconciliation reads the whole target
query, a page at a time, and counts distinct agents until it passes the limit.
A devices or agents query with no operator-supplied sort is paged by uid and
is not stopped by the cursor-offset cap; see
[Sorting and pagination](srql-language-reference.md#sorting-and-pagination).
A query that keeps offset paging still fails, instead of assigning part of
the selection, when the walk passes that cap.

A profile over its limit is refused whole. It is never cut down to the limit,
because which agents would be left out is not a choice the platform can make
for you. When a profile is refused:

- **Saving it fails** if it is enabled and its query already selects too many
  agents, with a message naming the limit.
- **Reconciliation assigns it to no agents**, so the assignments it made before
  are disabled. Assignments from other profiles and manual assignments are not
  touched, so the rest of each agent's add-on configuration is still delivered.
- **The profile card shows `refused`** with the same message, and
  **Reconcile now** reports it.
- **Core emits** the `[:serviceradar, :addon_profile, :target_limit_exceeded]`
  telemetry event on every refused reconcile and logs a warning when the
  refusal starts or the limit changes.

A profile can grow past its limit after it was saved, as agents enroll. Narrow
the target query, split the agents across profiles, or raise max targets.

## Status signals

Operators should expect three different states to reconcile:

| Signal | Source | Meaning |
| --- | --- | --- |
| Package state | Control plane package catalog | Whether the package is staged, approved, revoked, denied, and verified. |
| Desired assignment | Control plane agent config | Which add-on version and params an agent should run. |
| Observed status | Agent and host service | What is actually installed, active, unhealthy, or drifting on the host. |

When troubleshooting, avoid treating one signal as authoritative by itself. A package
can be approved but unassigned. An assignment can exist while an agent is offline. A
host service can be running an older package after a failed artifact download.

For systemd-backed add-ons, the host commands are still the fastest local truth:

```bash
sudo systemctl status serviceradar-agent.service --no-pager
sudo systemctl status serviceradar-netprobe.service --no-pager
sudo systemctl status serviceradar-workload-identity.service --no-pager
sudo systemctl status serviceradar.slice --no-pager
```

If systemd add-on installation fails with
`flag provided but not defined: -addon-bin`, roll out an agent release containing
the `--addon-binary` invocation fix through normal
[agent release management](./agent-release-management.md). Release activation uses
unaffected flags, so affected agents can self-update; the installed updater needs
no change. On restart, the fixed agent re-applies configuration and retries add-on
installation because its per-add-on failure state is held in memory.

A permanent add-on install refusal (an updater flag or validation refusal, an
unsupported layout, or an artifact checksum or signature failure) does not
block the rest of the agent configuration: the agent applies and acknowledges
the other sections and reports the add-on as failed. It does not repeat the
identical install on every poll. It retries as soon as the assignment changes
(version, artifact, or config) or the host's
`/usr/local/bin/serviceradar-agent-updater` is replaced, for example by an
agent package upgrade.

An add-on install or delivery failure, and a systemd unit stuck in
`auto-restart`, fail the canary immediately with `candidate_install_failed` or
`candidate_reported_unhealthy` and record the error on the rollout target,
instead of waiting for `candidate_health_timeout`. An agent that advertises
`addon.systemd.updater.unavailable` is marked incompatible
(`agent_updater_outdated`) for systemd add-ons. The privileged updater is
installed by the agent's OS package, and agent self-update does not replace it,
so the fix is to upgrade the agent package on that host. An agent that
advertises neither `addon.systemd.updater` nor
`addon.systemd.updater.unavailable` is too old to report its updater and is
marked incompatible (`agent_updater_unreported`) for systemd add-ons until the
agent is upgraded. Systemd add-ons also require agent 1.2.47 or newer: an agent
reporting an older version, or no version, is marked incompatible (`unsupported_agent_version`), is not sent the
package, and the fleet view shows "Agent upgrade required".

A rollout checks compatibility again each time it is about to start targets:
when it is created, before every batch, and when a paused rollout is resumed
or rotated past a failed canary. A queued agent that has become incompatible
is skipped with its reason and is never sent the candidate. A launched agent
whose failure coincides with such a report is skipped the same way and does
not pause the rollout or count against the candidate. If no agent is left that
can run the candidate and none ran it, the rollout ends `canceled` with
`no_eligible_targets`; a tracking source starts it again once an agent becomes
eligible, for example after its package is upgraded.

A paused rollout of a tracking source is also judged again on every reconcile.
A rolled-back target whose agent now reports itself incompatible, or whose
recorded error is the host updater lacking a flag the install needs, is
excluded with its compatibility reason (`agent_updater_outdated` for the
updater failure) and keeps its error. Once every rolled-back target is excluded
and no target is still rolling back, the rollout resumes, and ends `canceled`
with `no_eligible_targets` when no agent is left to run the candidate. A target
rolled back because the candidate itself failed keeps the rollout paused.

A paused profile rollout whose canary failed rotates past it automatically: the
failed agent is excluded and stays on its previous version, and the rollout
resumes on another pending agent. Rotation stops after three failed canaries,
and the rollout stays paused. Other paused rollouts, including assignment
rollouts paused after `candidate_health_timeout`, are not resumed by agent
recovery. Retry or resume them explicitly, or publish a newer add-on package
version that supersedes the paused rollout. When a rollout fails, its
per-target candidate overrides are cleared on every target.

The ServiceRadar UI classifies each effective row into exactly one operator state:

| Category | Meaning |
| --- | --- |
| Healthy / running | Fresh evidence matches the stable desired package. |
| Updating | An active rollout is converging and remains inside its health window. |
| Action required | A runtime failure, invalid or incompatible desired state, a paused or failed rollout, or a current ScaLibr scan whose `scanner_producer_version` is below 0.1.6. |
| Unavailable / stale | The agent is offline or evidence is too old to prove current health. |
| Expected inactive | A disabled config toggle or dormant ephemeral helper is behaving as designed. |
| Observed only | No assignment owns the reported built-in or historical runtime. Healthy observed-only rows are informational. |

Every non-healthy row includes a stable reason code and evidence age. Offline or
stale evidence is never mislabeled as a current runtime failure.

For `scalibr-endpoint-inventory`, metadata `scanner_producer_version` below 0.1.6
on the current endpoint-inventory scan means that producer still computes the
broken package-set hash. Upgrade the add-on to 0.1.9 or later. When that check
wins, the row is **Action required** with reason code
`stale_scanner_producer_version`, including an agent that has the scan and no
assignment or status. That row offers **Review rollout** while its rollout is
active or paused, and opens the package when a package is known and the rollout
is absent or no longer active or paused. The health detail keeps the upgrade
sentence when another state wins. Query the winning reason with
`in:addon_fleet addon_id:scalibr-endpoint-inventory reason_code:stale_scanner_producer_version`.

In **Add-on Fleet > Automatic rollouts**, use **Show finished** to reveal history
when active rollouts are present. When none are active, history appears automatically.
Use **Previous** and **Next** beneath the table to browse finished rollouts; active
rollouts remain visible on every page. **Review rollout** opens the page containing
the linked rollout and expands its details. Pagination covers the recent rollouts
loaded by the view, not the complete historical archive.

You can also inspect current add-on status through SRQL:

```text
in:addon_statuses sort:reported_at:desc limit:50
in:addon_statuses addon_id:netprobe state:unhealthy sort:reported_at:desc
in:addon_statuses addon_id:workload-identity active:true sort:reported_at:desc
```

For a host-side spot check, compare the running process path with the activated
version:

```bash
readlink -f /usr/lib/serviceradar/addons/netprobe/current
readlink -f /proc/$(pidof serviceradar-netprobe)/exe
readlink -f /usr/lib/serviceradar/addons/workload-identity/current
readlink -f /proc/$(pidof serviceradar-workload-identity)/exe
```

Those paths should point at the same versioned directory under the privileged root
in [On-host layout](#on-host-layout). The agent staging tree is not that root. If
the privileged `current` link changed but the running executable still points at an
older version, the systemd restart step failed or the host is running an older base
agent that does not fully reconcile systemd-backed add-ons.

## Pause, pin, and rollback

Operate add-ons through assignment and rollout state, not by hand-editing the
staging tree or the privileged runtime in [On-host layout](#on-host-layout).

- **Pause** stops new batches while preserving already-converged targets for
  diagnosis. **Resume** continues from persisted rollout state.
- **Cancel** removes candidate overrides that have not become authoritative and
  leaves the stable source unchanged.
- **Rollback** removes candidate overrides first, restores prior desired package and
  parameters, and waits for fresh recovery evidence before more targets advance.
- **Manual pin** opts a source out of future automatic candidates. Pinning is the
  normal way to hold a known version; it should not require deleting assignments.

After recovery, confirm observed status in **Add-on Fleet** or `in:addon_statuses`.
Use `systemctl` and `readlink` only when reported evidence indicates a host service or
activation failure.

Manual host intervention should be reserved for break-glass recovery when the agent
control stream is offline or systemd cannot start the service. If manual recovery is
required, record the active version path before changing it so the control-plane
assignment can be corrected afterward.

### Set policy across a native add-on

The hosted control plane can use `/v1/addons/:addon_id/update-policy` on the
cluster-only runtime listener (default port `4001`). Send the account token in
`X-ServiceRadar-Control-Plane-Authorization: Bearer <token>` for both requests.

- `GET` returns each assignment and profile with its policy and pin status,
  plus the count of active automatic rollouts in `data.active_auto_rollouts`.
- `PUT` applies the policy to all existing assignments and profiles for that
  add-on, including disabled ones. Send `Content-Type: application/json` and
  exactly one field, as in `{"update_policy":"manual_pin"}`. The response
  reports how many assignments and profiles changed and how many rollouts
  were canceled.

`manual_pin` sets `explicit_version_pin` to true and leaves each package
selection in place. After the pins commit, the control plane cancels active
automatic rollouts, including paused rollouts and those rolling back. Manual
rollouts are unaffected. If `PUT` returns `503`, use `GET` to check the pins
and retry the same request if automatic rollouts remain.

Use `{"update_policy":"track_latest_approved"}` to clear explicit pins and
resume tracking. The coordinator evaluates eligible sources on its next pass.

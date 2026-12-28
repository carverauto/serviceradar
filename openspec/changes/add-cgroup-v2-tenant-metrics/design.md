## Context
ServiceRadar already treats metrics as source-neutral telemetry that must be published to JetStream before persistence. [Issue #3493](https://github.com/carverauto/serviceradar/issues/3493) extends that model to cgroup-v2 hosts where a single device can host many tenant workloads. The product must not create a new stream, table, or UI family for one collector just because the source is cgroup-v2.

The counter behavior needed for `cpu.stat` and `io.stat` is specified in `add-monotonic-counter-metric-semantics`. This change builds on that contract by adding cgroup identity and collection scope.

## Goals / Non-Goals
- Goals: collect cgroup-v2 CPU, memory, process, and IO metrics; preserve tenant/workload identity as metric attributes; publish through the unified JetStream metric path; expose useful per-tenant views.
- Non-Goals: add a separate cgroup-specific metrics stream; trust tenant IDs supplied by untrusted plugins or workloads; require every deployment to model tenants as first-class database resources on day one.

## Decisions
- Decision: cgroup metrics use the same metric event envelope as host and plugin metrics.
  - Rationale: a user-provided collector that reports CPU, memory, disk, or network metrics should land in the same downstream shape regardless of source.
- Decision: the top-level resource remains the agent/device host, and cgroup identifiers are stored as attributes or dimensions on each metric point.
  - Rationale: the host is the attested identity. A cgroup path, tenant ID, container name, or Kubernetes label is contextual and can be spoofed unless bound to the gateway/agent ingest identity.
- Decision: cgroup reset anchors are per cgroup, not per host.
  - Rationale: a cgroup can be deleted and recreated without a reboot, so host boot time alone is not enough to distinguish counter resets from continued accumulation.
- Decision: initial UI surfaces are tables and drilldowns, not a separate resource hierarchy.
  - Rationale: the immediate operator need is "which tenant/cgroup is consuming resources on this host?" First-class cgroup resources can be added later if query patterns prove they are needed.

## Risks / Trade-offs
- High-cardinality cgroup paths can increase storage and query cost. Mitigation: collector include/exclude filters, path normalization, and bounded default collection scope.
- Tenant labels may be untrusted. Mitigation: mark cgroup and tenant attributes as observed metadata scoped to the attested agent/device, not authorization identities.
- Some hosts may not run cgroup-v2 or may lack permissions. Mitigation: detect support at runtime and publish health/status rather than failing the whole sysmon collector.

## Migration Plan
1. Ship cgroup collection disabled by default or scoped to configured roots.
2. Emit cgroup metrics through the unified metric pipeline with reset anchors and raw counters.
3. Add SRQL/web views that only appear when cgroup metrics are present.
4. Revisit first-class cgroup or tenant resources after query/cardinality data is available.

## First delivery for GitHub #3493

A workload is a dimension of a device. This delivery covers Linux slices
and Docker containers. It does not assign customer accounts, authorize on
observed labels or introduce an inventory resource. Explicit account mapping
and dashboard presets remain follow-up work.

- The operator can enable the cgroup-v2 reader in the node's sysmon.json.
  An empty root list selects only the root. Explicit roots enable bounded
  traversal. Gateway profiles still control whether sysmon runs.
- A host without cgroup v2 can run the signed Workload Identity add-on
  with Docker status and resource collection enabled. Only the add-on holds
  the daemon socket. It publishes a separate bounded snapshot for sysmon.
  Explicit cgroup collection takes priority over Docker metrics on that host.
  Neither path requires StarRocks or a DSM Web API credential.
- The existing metrics grant, edge spool, JetStream projection and telemetry
  writer carry sysmon.workload. Keep the exact uint64 value alongside the
  numeric representation. Point tags identify the path or container. Metadata
  holds descriptive names, slice, pod UID and Compose context. A cgroup's
  boot ID, device and inode (ctime fallback when boot ID is unavailable)
  or a Docker container's ID and start time form the reset anchor.
- GET /api/devices/:uid/workloads and Device Details share device
  authorization, metric permissions and a bounded SRQL time-series query.
  Report the newest memory and task gauges. Calculate CPU cores and I/O
  rates from exact raw integer pairs only within one device, agent,
  partition and instance. A reset, decrease or gap over five minutes has
  no rate. A new baseline is never interpreted as counter wrap.

---
sidebar_position: 18
title: Workload Identity
---

# Workload Identity

Workload Identity is a standalone native add-on that enriches host process and
network events with the workload context operators need during incident response:
cluster, namespace, pod, workload owner, container name, image, runtime labels, and
container ID.

It is intentionally independent from `serviceradar-netprobe`. Deploy it when you want
container and workload inventory, even if you are not collecting host network flows.
When both add-ons are enabled, ServiceRadar joins Workload Identity metadata with
attributed flows upstream.

## Why it is separate from netprobe

Process attribution and workload metadata have different lifecycles:

- `netprobe` observes sockets, packets, and process attribution.
- Workload Identity observes container runtime and orchestration metadata.
- The base agent owns assignment, config delivery, artifact verification, status, and
  transport to the gateway.
- The core pipeline coalesces events by host, PID generation, cgroup/container ID,
  runtime ID, and time.

This split avoids making flow attribution a prerequisite for workload inventory and
keeps runtime-specific integrations out of the packet-capture hot path.

## Data sources

The collector prefers node-local sources:

- **Cgroups and process metadata** provide container ID and PID-to-cgroup hints.
- **CRI runtime sockets** resolve container IDs to pod sandbox, namespace, pod UID,
  container name, image, labels, and annotations on Kubernetes nodes.
- **Docker Engine socket** supports running-container enrichment or
  [Docker status inventory](#optional-docker-status-inventory) with
  [optional resource metrics](#optional-docker-resource-metrics).
- **Optional orchestration overlay** may add cluster ID, workload owner, and richer
  metadata when a deployment chooses to run a Kubernetes operator/controller.

The minimal viable path is cgroup plus CRI enrichment on each worker node. It does not
require broad Kubernetes API access by default.

## Current implementation status

Kubernetes worker enrichment is supported through the local CRI runtime socket. That
path resolves container IDs to pod namespace, pod name, pod UID, container name, and
image without granting ServiceRadar broad Kubernetes API access.

Docker and Docker Compose hosts are supported through a separate Docker Engine socket
backend. The `docker` mode resolves container ID, container name, image, runtime PID,
labels, and Compose project/service labels when present. If runtime type is left on
auto, the collector tries CRI first and falls back to Docker when Docker Engine is the
available local runtime.

## Kubernetes model

On Kubernetes workers, run the add-on on every node that runs ServiceRadar agents or
netprobe. The collector reads the local CRI socket, usually one of:

```text
/run/containerd/containerd.sock
/var/run/containerd/containerd.sock
/var/run/crio/crio.sock
```

For quick validation on a node, use `crictl` against the same socket:

```bash
sudo crictl pods
sudo crictl ps
sudo crictl inspect <container-id>
sudo crictl inspectp <pod-sandbox-id>
```

Workload context is deployment metadata. In the clean model, set a stable context
name in the add-on assignment or provide it through a small cluster-level operator.
Without that value, the collector can report node-local workload metadata but cannot
safely distinguish two clusters that share namespace and pod names.

Recommended context names are stable, human-meaningful values such as
`prod-us-central-1` or `demo-cp3`. Do not derive workload context from namespace or
pod names alone.

## Docker and Docker Compose model

In `docker` mode or when `auto` selects Docker, the collector lists running
containers. Useful fields include:

- Container ID and container name.
- Image repository, tag, and digest when available.
- Docker labels.
- Compose project, service, and one-off container markers.

### Optional Docker status inventory

On a Docker host such as a NAS, use the native Workload Identity add-on to
inventory stopped containers as well as running ones. Choose this mode when
you need lifecycle state. Keep `docker` or `auto` for PID and image enrichment.
The status mode replaces the normal Docker projection for that assignment.

```json
{
  "enabled": true,
  "runtime": {
    "type": "docker-status",
    "socket": "/var/run/docker.sock"
  },
  "max_identities": 256
}
```

The collector uses the first nonblank setting from `runtime.socket` and
`docker_endpoint`. If that socket is unavailable, collection fails. Leave both
blank to discover `/var/run/docker.sock` or `/run/docker.sock`.

The collector lists containers with `all=true` and inspects each selected ID.
The inventory pass has a 30-second deadline. Response limits are 8 MiB for
the list and 1 MiB per inspection, including HTTP headers.

Each identity in the local `latest.json` snapshot includes a container ID and
name. The collector includes Compose labels only when both project and service
are valid. It accepts the optional one-off label as `true` or `false`, ignoring case.
The following annotations travel with the existing workload identity record.

| Annotation | Meaning |
| --- | --- |
| `docker.state` | Current lifecycle state, including created, running, restarting and exited |
| `docker.health` | `starting`, `healthy` or `unhealthy` for running containers. Missing or unrecognized health and all other container states yield `unknown`. |
| `docker.restart_count` | Restart count when Docker supplies one |
| `docker.exit_code` | Last exit code for exited or dead containers when available |

Check snapshot age and `degradation_reason` before interpreting an absence.
A failed list, timeout or total inspection failure leaves the prior snapshot
in place. On collection failure, `--once` exits with a nonzero status in this
mode. The daemon retries at the next refresh. A partial inspection or
truncation marks the new snapshot degraded.
The inventory pass inspects at most 1,024 containers and honors a lower
`max_identities`. A completed one-off job may have exited normally. A running
container alone does not establish application availability.

Only the native collector needs access to the socket. It issues GET requests
and omits commands, environment, paths, unrelated labels and health logs from
this snapshot. Docker socket access is privileged even with a read-only bind
mount. Keep it out of the base agent, WASM plugins and remote listeners.

For Docker CPU, memory, task and disk readings, see
[Docker hosts and NAS devices](./sysmon-profiles.md#docker-hosts-and-nas-devices).

### Optional Docker resource metrics

Measure running containers on Docker hosts, including systems that use
cgroup v1. The collector uses [one-shot stats](https://docs.docker.com/reference/api/engine/version-history/#v141-api-changes)
from Docker Engine API 1.41 or later. In **Settings > Agents > Add-ons**,
configure Workload Identity 0.1.15 with the following assignment.

```json
{
  "enabled": true,
  "runtime": {"type": "docker-status"},
  "collect_docker_metrics": true,
  "refresh_interval_s": 60
}
```

The switch defaults to off and works only in `docker-status` mode. Keep the
privileged Docker socket on the native collector. Only the local spool is
needed to verify collection.

`collect_docker_metrics` is defined in `addons/workload-identity/config.schema.json`
and configured per Workload Identity add-on profile or assignment rather than as
a global toggle under `/api/v1/settings/runtime-features`. For Linux cgroup v2
workload resource metrics (`collect_cgroups`), use **Settings -> Host Health**
(`/settings/sysmon`) as described in
[Workload metrics on Linux](./sysmon-profiles.md#workload-metrics-on-linux).

After publishing inventory, the collector samples up to the first 128 running
containers with valid start times. After each usable stats reply, it inspects
that container again to confirm the full ID, running state and start time.
If the container stopped or restarted, the collector discards the sample
and leaves inventory intact. The next refresh can establish a new baseline.

At most four containers are sampled at once. Stats and verification share
a 3-second timeout per container. Each response is limited to 1 MiB. After
10 seconds the collector cancels outstanding reads and keeps verified samples
in inventory order. It waits at least 10 seconds between refreshes.

For partial results, the add-on logs counts only. `timeouts` includes reads
canceled at the 10-second deadline. `request_or_decode_errors` counts failed
requests and undecodable replies. `invalid_or_empty` counts decoded replies
with an invalid time, mismatched ID or no usable measurements. At the end
of the pass, the collector also counts and drops individual readings dated
after completion or more than five minutes before it. Other verified readings
remain in the snapshot.
`unverified_instance` counts re-inspections that could not confirm the same
running instance. `skipped` counts containers left unqueried because of
invalid or missing start times, the container limit or the deadline.

The collector atomically replaces `resource-metrics.json` (up to 1 MiB)
beside `latest.json`. Check the file in
`/var/lib/serviceradar/workload-identity/spool` or your configured `spool_dir`.
The top-level `observed_at_unix_nano` records when the collector prepared
the snapshot. An empty `workloads` array means no verified samples were
available. Check the diagnostic counts even if `--once` succeeded.

Each workload has its own `observed_at_unix_nano` from Docker's read time
and a `reset_anchor` of `<full container ID>:<start time in Unix nanoseconds>`.
CPU time in microseconds and block I/O bytes and operations are cumulative
`counters`. Memory bytes and task counts are current `gauges`. Treat missing
measurements as unavailable, never as zero. For
example, a host may report CPU and memory without PID or block I/O data.

The Go agent publishes workload metrics to JetStream through sysmon.
If you change `spool_dir`, put the full path to `latest.json` in
`workload-identity-snapshot.path` in the agent's configuration directory.
After a refresh, check for recent memory samples in SRQL and match the host
and container ID.

```text
in:timeseries_metrics metric_type:sysmon.workload metric_name:workload.memory.current time:last_15m limit:20
```

## Security model

Workload Identity needs access to sensitive local runtime metadata. Treat it as a
privileged host collector:

- Run it as a separate systemd service under `serviceradar.slice`.
- Mount runtime sockets read-only where possible.
- Use AppArmor or SELinux profiles where the host policy supports them.
- Avoid broad Kubernetes API credentials by default.
- Prefer node-local CRI and Docker lookups for the first enrichment pass.
- Surface degradation counters when runtime sockets are unavailable or metadata joins
  are incomplete.

## Configuration

Enable the add-on from **Settings > Agents > Add-ons** after approval. A minimal
Kubernetes worker assignment should include:

```json
{
  "enabled": true,
  "context_name": "prod-us-central-1",
  "runtime": {
    "type": "containerd",
    "socket": "/run/containerd/containerd.sock"
  }
}
```

A Docker Compose host can use:

```json
{
  "enabled": true,
  "runtime": {
    "type": "docker",
    "socket": "/var/run/docker.sock"
  }
}
```

If `runtime` is omitted or set to `{"type": "auto"}`, the collector discovers common
CRI sockets first and then common Docker sockets such as `/var/run/docker.sock`.

## Recommended rollout sequence

Use a canary before enabling workload enrichment across a cluster:

1. Pick one worker node with known running pods or containers.
2. Confirm the base agent on that node is new enough to install systemd-backed
   add-ons and report their status.
3. Assign `workload-identity` with an explicit `context_name` and runtime socket when
   possible.
4. Confirm `serviceradar-workload-identity.service` is active and the running binary
   resolves to the activated add-on version.
5. Validate the runtime directly with `crictl` or `docker` on the same host.
6. Confirm fresh `in:addon_statuses addon_id:workload-identity` rows.
7. Confirm workload rows include useful operator fields such as namespace, pod,
   container name, image, Compose project/service, or Docker labels depending on the
   runtime.
8. Expand to the rest of the cluster or Docker cohort.

If multiple Kubernetes clusters or container environments report into the same
ServiceRadar deployment, treat `context_name` as required operational metadata.
Namespace and pod names are not unique across clusters.

## Emitted fields

This table covers CRI and standard Docker enrichment. For `docker-status`,
see [inventory](#optional-docker-status-inventory) and
[resource metrics](#optional-docker-resource-metrics).

| Field | Kubernetes CRI | Docker / Compose | Notes |
| --- | --- | --- | --- |
| Container ID | Yes | Yes | Primary join key for containerized processes. |
| Container name | Yes | Yes | Docker Compose names may include project and replica suffixes. |
| Image | Yes | Yes | Digest availability depends on runtime metadata. |
| Namespace | Yes | No | Kubernetes namespace from pod sandbox metadata. |
| Pod name / UID | Yes | No | Requires CRI pod sandbox lookup. |
| Workload owner | Optional context overlay | No | Deployment/StatefulSet/DaemonSet owner usually requires Kubernetes API or operator metadata. |
| Context name | Assignment or overlay | Assignment | CRI does not expose kubeconfig context names or another reliable global context identity. |
| Compose project/service | No | Yes, when labels exist | Uses standard Compose labels. |

The collector should publish bounded snapshots and lifecycle changes to the local
spool directory. The base agent reads those snapshots and sends them to the gateway;
netprobe is not required to consume them locally.

The inventory data path is:

```text
runtime/cgroup metadata -> workload-identity -> local spool
local spool -> base agent -> agent-gateway -> core workload current state
core workload current state -> flow details, attributed flows, inventory surfaces
```

This path is intentionally independent from netprobe. A deployment can use Workload
Identity for container inventory without host flow attribution, and a deployment can
use netprobe on bare-metal hosts without any container runtime metadata.

## Validation

On a host:

```bash
sudo systemctl status serviceradar-workload-identity.service
sudo journalctl -u serviceradar-workload-identity.service -n 100 --no-pager
readlink -f /proc/$(pidof serviceradar-workload-identity)/exe
sudo find /var/lib/serviceradar/workload-identity/spool -maxdepth 1 -type f -ls | tail
```

That executable should match the privileged `current` link in
[On-host layout](./native-addons.md#on-host-layout).

For Kubernetes/containerd:

```bash
sudo crictl pods | head
sudo crictl ps | head
```

For standard Docker enrichment:

```bash
sudo docker ps --format '{{.ID}} {{.Names}} {{.Image}}'
sudo docker inspect <container-id> --format '{{json .Config.Labels}}'
```

For `docker-status`, compare a fresh `latest.json` with the full container list,
including stopped containers:

```bash
sudo docker ps --all --no-trunc --format '{{.ID}} {{.Names}} {{.State}}'
```

In ServiceRadar, validate that attributed flow details and process listener views show
namespace, pod, container name, image, and cluster where available.

Useful SRQL checks:

```text
in:addon_statuses addon_id:workload-identity sort:reported_at:desc limit:50
in:attributed_flows time:last_1h attribution_status:attributed sort:time:desc limit:50
in:attributed_flows time:last_1h workload_namespace:demo sort:time:desc limit:50
```

For a quick database-side smoke check in an operational tools pod, verify recent
workload rows by agent:

```sql
SELECT agent_id, count(*) AS workloads, max(observed_at) AS newest
FROM platform.workload_identity_current
GROUP BY agent_id
ORDER BY agent_id;
```

For attributed-flow joins, inspect whether process attribution rows have container
IDs and whether the same container IDs exist in `workload_identity_current`. A
container ID present in both tables but missing from the UI usually indicates an
upstream join or backfill problem rather than a node collector problem.

## Troubleshooting

### Workload is blank for a process

Check:

- The collector is installed and active on the same host.
- The runtime socket path matches the host runtime.
- The process is inside a container cgroup.
- The container was still known to the runtime when enrichment ran.
- The event is inside the configured metadata retention/correlation window.
- The base agent release is new enough to report systemd-backed add-on status and
  ingest workload identity snapshots.
- `context_name` is set when multiple Kubernetes contexts or container
  environments report into the same ServiceRadar deployment.

### Context name is missing

Set `context_name` in the assignment or deploy the optional context overlay. Node-local
CRI data can usually identify namespace and pod, but kubeconfig context names are not
reliably available from the runtime socket alone.

### Docker host reports CRI errors

Docker-only and Docker Compose hosts do not necessarily expose CRI v1. If an older
collector logs an error such as `unknown service runtime.v1.RuntimeService`, update to
a workload-identity add-on version with Docker backend support or set the assignment
runtime to:

```json
{
  "runtime": {
    "type": "docker",
    "socket": "/var/run/docker.sock"
  }
}
```

Docker hosts will not have Kubernetes pod or namespace fields unless an additional
orchestration overlay supplies them. See [Emitted fields](#emitted-fields) for
the expected metadata in each mode.

### Multiple contexts look identical

CRI data is node-local and does not contain a durable global context identity. Set
`context_name` in the add-on assignment for every Kubernetes context or container
environment, or deploy an overlay that stamps context metadata onto the node-local
collector config. Without that, two contexts can legitimately produce the same
namespace, pod, and container names.

### Container ID exists but pod metadata is missing

Use `crictl inspect` and `crictl inspectp` on the node. If CRI returns the sandbox and
container metadata, the problem is likely in collector parsing or upstream join
timing. If CRI does not return it, the container may have exited before enrichment or
the collector may be pointed at the wrong runtime socket.

## Relationship to attributed flows

Attributed flows combine multiple streams:

- NetFlow or host flow observations provide the network tuple and traffic counters.
- `netprobe` provides process/socket attribution.
- Workload Identity provides runtime and orchestration metadata.
- Core joins the streams and exposes them through SRQL, flow details, and dashboard
  map enrichment.

This means Workload Identity improves more than one UI surface. It is useful for
agent inventory, process listeners, flow forensics, and future workload-level search,
even when a deployment does not enable host flow capture.

## Retention and scale

Workload identity is state-like metadata, not a high-cardinality packet stream. The
collector should publish bounded snapshots and lifecycle changes, while the core keeps
the latest identity by partition, agent, and container ID. Historical retention should
be long enough to enrich delayed flow and process events, but short enough to avoid
turning runtime inventory into an unbounded forensic log.

For high-volume clusters, watch these classes of metrics:

- Runtime list/inspect latency and failures.
- Snapshot size by node and runtime source.
- Queue lag and dropped metadata updates.
- Current workload rows by agent.
- Attributed-flow rows with container ID but missing workload identity.

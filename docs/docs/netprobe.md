---
sidebar_position: 17
title: Host Network Visibility
---

# Host Network Visibility

Host Network Visibility uses the `serviceradar-netprobe` native add-on to observe
host network activity, attribute flows to local processes, and emit evidence that
ServiceRadar can join with NetFlow records, passive fingerprints, workload metadata,
and threat intelligence.

`netprobe` is a privileged Rust service. It is intentionally separate from the base
`serviceradar-agent`: the agent assigns, verifies, configures, and reports the add-on,
while `netprobe` owns host-level packet and socket collection.

Process-to-flow attribution is the add-on itself. Assign netprobe with
`enabled: true` and it attaches host-wide eBPF kprobes; that path does not
wait for a Visibility Profile. Packet capture, DPI, and fingerprinting are
the extra policy surface: operators set those in
[Visibility Profiles](./visibility-profiles.md)
(`Settings -> Network Services -> Visibility Profiles`), which name the NIC
and target devices. Assign netprobe first. Add a profile only when you want
passive capture on a real interface.

## What netprobe does

`serviceradar-netprobe` provides three related data streams:

- **Flow observations.** Low-overhead host flow capture and classification for local
  traffic that may not be visible to external NetFlow exporters.
- **Process attribution.** Kernel-derived socket/process context, including PID,
  TGID, UID, GID, process name, and the socket tuple used for correlation.
- **Passive evidence.** Host network evidence that can feed device fingerprinting and
  later enrichment layers.

The central pipeline joins these observations with NetFlow rows. This keeps raw host
observations available long enough for delayed NetFlow batches, but avoids requiring
every worker node to receive every NetFlow observation and perform the join locally.

Use this add-on when you need to answer questions such as:

- Which process on this worker owned one endpoint of a NetFlow conversation?
- Which agent observed the process evidence used for the join?
- Did a NetFlow row match process attribution, workload identity, or threat intel?
- Is the host collector dropping events, falling back to cold metadata reads, or
  running above the expected CPU budget?

## eBPF and AF_XDP roles

`netprobe` uses eBPF for process and socket attribution. eBPF programs publish
socket lifecycle and process context into bounded maps/ring buffers, which the Rust
service consumes into an in-memory attribution cache. This is the primary source for
PID/TGID/UID/GID/comm/socket tuples and avoids hot-path `/proc/net/tcp` walks.

At startup, Netprobe selects a capture method for each interface in
`capture_interfaces`. Both methods feed the same DPI and fingerprinting pipeline.

- On an IPv4 or IPv6 default-route interface and its underlying devices (such as
  a VLAN parent or bond member), a traffic control (TC) tap copies bounded samples
  of TCP and UDP payload traffic on ingress and egress. Packets continue through
  the host stack, so a single-NIC host can capture traffic on its primary interface.
- For other interfaces, use only dedicated capture or mirror ports. XDP redirects
  incoming frames to AF_XDP sockets, which can prevent delivery to the host stack.
  Redirected frames bypass TC, so p0f, passive device census and mDNS do not
  observe them.

Netprobe enumerates IPv4 default routes across all routing tables, including ECMP
members and nexthop objects. If that enumeration fails or is incomplete, Netprobe
uses the TC tap on every capture interface and attaches no XDP redirect.

For partial capture failures, see [Add-on reports degraded](#add-on-reports-degraded).

Cold-path `/proc` reads are reserved for metadata that the kernel events do not carry
directly, such as process command line and cgroup/container hints. These reads must be
bounded, cached by PID generation, and surfaced through degradation metrics so an
operator can see when enrichment falls back or is incomplete.

## Deployment model

For pushed-artifact installs, the active binary is the privileged `current` link in
[On-host layout](./native-addons.md#on-host-layout), not a path under the
agent-writable staging tree.

Production deployments should run it as a native add-on systemd unit under
`serviceradar.slice`, not as a child process of `serviceradar-agent`. The agent still
owns desired state: assignment, artifact verification, config delivery, health
reporting, and drift detection.

On Kubernetes worker nodes, run `netprobe` on the host where the agent is installed.
It observes the node kernel and host interfaces. Workload, pod, namespace, and image
metadata are provided by the separate [Workload Identity](./workload-identity.md)
add-on and are joined upstream.

Do not assign `netprobe` to the in-cluster `k8s-agent` pod. That identity does not
own the worker kernel, systemd, BPF filesystem, host interfaces, or netprobe
bootstrap config path. Target the ServiceRadar agent installed on each worker node
instead.

The base agent reports desired and observed add-on state to ServiceRadar, but it does
not supervise `netprobe` as a child process. The expected host shape is:

```text
serviceradar.slice
  serviceradar-agent.service
  serviceradar-netprobe.service
  serviceradar-workload-identity.service
```

This keeps BPF/network privileges and CPU accounting isolated from the base agent.

## Requirements

- Linux agent hosts.
- A ServiceRadar release that includes the `netprobe` native add-on artifact.
- Kernel support for eBPF maps/ring buffers and BTF where required by the loaded
  programs.
- Host privileges for packet capture and BPF loading, typically a constrained
  combination of `CAP_BPF`, `CAP_NET_ADMIN`, `CAP_NET_RAW`, and access to bpffs and
  cgroup metadata. Older kernels may require broader capabilities.
- Explicit capture interface allowlist. Avoid `any` and wildcard interface names.
- Open firewall path from the agent host to the configured ServiceRadar gateway.

### Privileges after startup

netprobe starts as root only long enough to load its eBPF programs and seed the
initial listener inventory, then drops to the `serviceradar` account. After the drop
it keeps exactly one capability,
`CAP_SYS_PTRACE`, in its permitted and effective sets. The inheritable and ambient sets
stay empty, so nothing netprobe starts inherits it. The service unit lists
`CAP_SYS_PTRACE` in `CapabilityBoundingSet` and not in `AmbientCapabilities`.

netprobe uses it only for read access to `/proc/<pid>/exe` and `/proc/<pid>/root` of
processes owned by other users. It never attaches to or traces a process. That access
lets netprobe resolve a listening or attributed process's executable to the installed
package that owns it. It reads dpkg, apk or the rpm sqlite database inside the process's
own root, so a container resolves against its image's packages. Each executable is
resolved once per inode and cached, and the result travels on flow attribution events
and listener snapshot entries as `executable_ownership`.

If the capability is unavailable, for example because the unit's bounding set was
changed, netprobe logs a warning and keeps running. Ownership of other users' processes
is then reported as `NOT_PERMITTED`.

The bounding set also lists `CAP_SYS_ADMIN`, which only the root startup phase uses.
Debian-derived kernels (Debian, Ubuntu, Proxmox) default `kernel.perf_event_paranoid`
to a level above 2. On a Proxmox kernel at level 4 the kernel refuses
`perf_event_open()` without `CAP_SYS_ADMIN`, and `CAP_PERFMON` does not substitute.
Attaching the process attribution probes makes that call. The drop described above
removes `CAP_SYS_ADMIN` from the running process.

`CAP_DAC_READ_SEARCH` is in the bounding set for the same startup phase. Before the
drop, netprobe reads `/proc/net/tcp`, `/proc/net/tcp6` and each process's
`/proc/<pid>/fd` once, to inventory the TCP listeners that were already open when it
started. Another user's `/proc/<pid>/fd` cannot be opened with `CAP_SYS_PTRACE`
alone. The drop removes `CAP_DAC_READ_SEARCH` along with `CAP_SYS_ADMIN`.

List host interfaces before enabling capture:

```bash
ip -o link show
```

## Configuration

Enable the add-on from **Settings > Agents > Add-ons** after the package has been
approved. Target individual agents or a cohort and provide the add-on parameters
validated by the package schema. `enabled: true` is enough for process
attribution and `in:attributed_flows`. Add a
[Visibility Profile](./visibility-profiles.md) only when you also want
per-device packet capture, DPI, or fingerprint bindings.

A minimal host configuration should include:

```json
{
  "enabled": true,
  "capture_interfaces": ["eth0"],
  "flow_attribution_ipc_batch": true,
  "emit_raw_flow_attribution_events": true
}
```

`enabled` turns on eBPF process attribution. `capture_interfaces` is optional and is
only needed for passive packet capture, DPI, and fingerprinting; an empty list still
allows process attribution. `flow_attribution_ipc_batch` should stay enabled unless
you are debugging an older agent framing problem. `emit_raw_flow_attribution_events`
keeps the central join path fed with process observations for delayed NetFlow rows.

Keep raw observations enabled when you want central NetFlow-to-process joins. If a
deployment does not need unmatched-observation history, lower the warehouse
`attribution` retention (see [Privacy and retention](#privacy-and-retention))
rather than disabling process attribution at the edge.

For large fleets, prefer assigning by cohort or control-plane-derived host inventory.
Do not maintain static per-agent host-slice lists in Helm values for production-scale
deployments.

## Recommended rollout sequence

Use a staged rollout for host network visibility:

1. Assign `netprobe` to one canary host that already has NetFlow involving that host.
2. Confirm `serviceradar-netprobe.service` is active and the running binary resolves
   to the activated add-on version.
3. Confirm fresh `in:addon_statuses addon_id:netprobe` rows for the canary.
4. Confirm `in:attributed_flows` shows new rows from that agent and includes TCP,
   UDP, or ICMP coverage expected for the traffic being tested.
5. Check `pidstat` and the add-on metrics endpoint for sustained CPU, drops, queue
   lag, stale entries, and duplicate suppression.
6. Expand to a small worker cohort, then to the full target fleet.

Do not treat a low CPU number alone as success. A healthy rollout also has bounded
ring-buffer lag, stable cache size, low drop counters, and an attribution hit rate
that matches the traffic and NetFlow visibility available to ServiceRadar.

## Data model and query surfaces

`netprobe` evidence is consumed by the central attribution pipeline and exposed in:

- `in:attributed_flows` SRQL queries for joined NetFlow/process rows.
- NetFlow flow details when an attributed process match exists.
- Dashboard NetFlow map popovers when a flow path has attribution evidence.
- Agent/device details through process listener and add-on status surfaces.

The central join uses the flow tuple, protocol, agent/host ownership, process
metadata, optional container ID, and workload identity metadata. When a flow
endpoint is a Kubernetes public VIP (LoadBalancer / Gateway / ExternalIP), core
also consults [public endpoint inventory](./k8s-public-endpoint-inventory.md)
to map `VIP:port → podIP:targetPort` and match netprobe on the **post-DNAT**
backend socket, then attaches public endpoint ownership to the attributed flow
(see the [SRQL attribution contract](./srql-language-reference.md#attributed_flows)).
TCP, UDP, and ICMP rows may appear
in attributed flows; ICMP uses protocol-specific matching because it does not
have TCP/UDP ports.

The normal data path is:

```text
netprobe -> base agent -> edge record or agent-gateway -> core -> JetStream flows.attribution.observations
NetFlow collector -> JetStream flows.raw.* -> EventWriter -> warehouse (observations + ocsf_network_activity)
correlator joins observations to flows in the warehouse ------------------^
Workload Identity -> base agent -> agent-gateway -> core (CNPG workload_identity_current, matched-row enrichment)
k8s-inventory -> NATS -> EventWriter -> public_endpoints_current (VIP mapping)
```

Which of those two agent exits is used is in [Data Pipeline](./data-pipeline.md).
Both still publish on `flows.attribution.observations`.

Each observation also keeps netprobe's `executable_ownership` reference in the
`executable_ownership` column of `flow_process_attribution_observations`: the
resolution state, and for a resolved executable the owning package and the
`package_identity_key` core derives for it, the same key vulnerability
assessments use for that inventory package.

The join happens centrally so ServiceRadar can retain enough host evidence for
delayed NetFlow batches and can enrich the same flow record with workload identity,
public VIP ownership, reverse DNS, service-port mapping, threat intelligence, and
future investigation signals. The edge collector should suppress duplicate
observations and keep queues bounded, but it should not be responsible for
fleet-wide joins. Host agents never need Kubernetes API credentials for VIP
ownership—that stays on the in-cluster inventory Deployment.

Common SRQL entry points:

```text
in:attributed_flows time:last_1h attribution_status:attributed sort:time:desc limit:50
in:attributed_flows time:last_1h protocol_name:udp sort:time:desc limit:50
in:attributed_flows time:last_24h ip:198.51.100.10 sort:time:desc limit:50
in:attributed_flows time:last_24h service_name:serviceradar-web sort:time:desc limit:50
in:attributed_flows time:last_24h port:22 sort:time:desc limit:50
in:flows time:last_24h port:22 sort:time:desc limit:50
in:public_endpoints port:22 limit:50
in:attributed_flows time:last_1h stats:"count(*) as total by agent_id, attribution_status" sort:total:desc
in:addon_statuses addon_id:netprobe sort:reported_at:desc limit:50
```

**Bidirectional helpers (no cross-field `OR`):** use `ip:` for either endpoint
address and `port:` for either endpoint port. Do not write
`(dst_port:22 OR src_port:22)` — that is not valid SRQL. See the
[SRQL Cookbook](./srql-cookbook.md#attributed-flows-and-public-endpoints) and
[language reference](./srql-language-reference.md).

## Validation

On an agent host:

```bash
sudo systemctl status serviceradar-netprobe.service
sudo journalctl -u serviceradar-netprobe.service -n 100 --no-pager
sudo ss -plunt
readlink -f /proc/$(pidof serviceradar-netprobe)/exe
```

That executable should match the privileged `current` link in
[On-host layout](./native-addons.md#on-host-layout).

Confirm the metrics endpoint if enabled:

```bash
curl -s http://127.0.0.1:9417/metrics
```

Useful metric classes include:

- eBPF events received, dropped, and parse failures.
- Attribution cache hits, misses, stale entries, and eviction counts.
- Ring buffer queue lag and backpressure/drop counters.
- Raw observations emitted and duplicate observations suppressed.
- Both capture methods contribute to `netprobe_packets_processed_total` and
  `netprobe_packets_dropped_total`. The drop counter includes lost TC perf
  samples, so an increase does not imply that the host dropped traffic.
- Cold-path metadata enrichment counts and failures.

In the ServiceRadar UI:

- **Settings > Agents > Add-ons** shows package approval and assignment state.
- The agent detail page shows installed, active, unhealthy, and drift state.
- **Observability > Attributed Flows** shows the joined flow/process view.
- NetFlow flow details show matching process attribution when a join exists.

## Troubleshooting

### Add-on is assigned but inactive

Check the agent detail page for add-on drift. Then inspect the host unit:

```bash
sudo systemctl status serviceradar-netprobe.service
sudo journalctl -u serviceradar-netprobe.service -n 200 --no-pager
```

Common causes are unsupported architecture, failed artifact verification, missing BPF
capabilities, or a blocked gateway connection. An interface allowlist that does not
match host interfaces does not stop netprobe; see
[Add-on reports degraded](#add-on-reports-degraded).

A journal entry of `failed to attach attribution probe ... perf_event_open failed:
Permission denied` means the installed unit predates netprobe 0.2.82 and the host's
`kernel.perf_event_paranoid` is above 2. Roll the add-on to 0.2.82 or later; do not
lower the sysctl.

The unit allows five failed starts within five minutes (`StartLimitBurst=5`,
`StartLimitIntervalSec=300`), then systemd stops restarting it. The add-on status
then reports `circuit_open` with the unit's failure, and the agent does not reinstall
the same artifact and config. Fix the cause and change the assignment (new version or
config). The agent clears the unit's failed state before it starts the new content.

If the assignment targets `k8s-agent`, move it to the worker-node agent. The
in-cluster Kubernetes agent intentionally skips host-level netprobe activation and
visibility bootstrap writes so pod filesystem constraints do not block normal config
updates.

### Add-on reports degraded

A degraded Netprobe still counts as running for rollout and process attribution.
Check the health details to see which interfaces need attention.

- `capture_interfaces.missing` lists absent interfaces that Netprobe skipped.
  Compare the assignment with `ip -o link show` on the host. Interface names can
  differ across a fleet, especially on hosts with bridges or bonds.
- `capture_interfaces.disabled` lists interfaces that remain available on the
  host but lost capture during setup. If AF_XDP binding or XDP attachment fails
  alongside a confirmed default-route TC tap, Netprobe logs
  `netprobe mirror capture disabled` and keeps the tap running. The same failure
  stops startup on a mirror-only host. If default-route capture initialization
  fails, Netprobe can fall back to process attribution alone.
- `capture_interfaces.payload_unavailable` lists interfaces still running TC
  without DPI or payload fingerprinting. If the tap's perf buffers fail to open,
  look for `netprobe TC packet tap disabled` in the journal. Passive device
  census, p0f SYN fingerprinting and any active mDNS collection continue.

### No attributed flows

The correlator normally waits two minutes after each pass completes before
starting the next pass. `FLOW_ATTRIBUTION_CORRELATOR_INTERVAL_MS` overrides this
interval. Failed passes retry after twice the interval, doubling on consecutive
failures up to the larger of the 15-minute flow lookback window and the configured
interval. The first retry is also capped at that limit. A successful pass resets
the delay. The correlator logs one warning per failure streak and one recovery
message; pass health metrics continue on every applicable pass, including failures.

Confirm:

- NetFlow data is arriving for the same time range.
- Host raw observations are arriving from the agent that owns one endpoint.
- The source/destination tuple and protocol are supported.
- Clock skew between the NetFlow exporter and agent host is within the join window.
- Raw observations expire by whole warehouse partitions at the `attribution`
  retention (default 30 days), far outside the 30-minute correlation window, so
  a missing row points at publish/load rather than expiry (see
  [Privacy and retention](#privacy-and-retention)).
- `emit_raw_flow_attribution_events` is enabled when using central delayed joins.
- The add-on status row is fresh in `in:addon_statuses addon_id:netprobe`.

For protocol coverage, TCP and UDP attribution are expected first. ICMP requires
protocol-specific tuple extraction because there are no TCP/UDP ports to correlate.

### No process listeners on the device page

The listener inventory is read once at startup from procfs and kept current from
kernel events after that: a socket entering `LISTEN` adds a row, its close removes
it, and a row is kept for as long as the process that opened it is running. Before
netprobe 0.2.83 the listen event reached userspace without a process owner and was
discarded, so the inventory stayed empty on every host.

Check the inventory on the host first:

```bash
sudo journalctl -u serviceradar-netprobe | grep 'listener inventory seeded'
curl -s http://127.0.0.1:9417/metrics | grep -E 'cache="socket_inventory"|stream="process_snapshot"'
```

- No `listener inventory seeded` line means the installed add-on predates 0.2.83.
- A `socket_inventory` count of zero on a host that has listeners points at the
  startup read; a non-zero count with no `process_snapshot` events emitted points at
  snapshot delivery.
- A `not served -- no collector_ip has been supplied` warning means the agent has not supplied the
  collector address, and netprobe does not serve a snapshot without one.
- Snapshots that are emitted but never shown point at the device record. A snapshot is
  attached to the device its agent is linked to, whatever address it was collected from,
  and is dropped when that agent has no live device of its own.

Only TCP listeners in the host's own network namespace are seeded at startup.
Listeners inside a container's network namespace appear when they are next opened.

### CPU is higher than expected

Use `pidstat`, service metrics, and queue/drop counters together:

```bash
sudo pidstat -p "$(pidof serviceradar-netprobe)" 1 30
curl -s http://127.0.0.1:9417/metrics | grep -E 'netprobe_.*(drop|lag|attribution|metadata)'
```

Sustained CPU usually comes from one of four places: packet rate, ring-buffer drain
pressure, attribution-cache churn, or cold-path metadata enrichment. The target
architecture is event-driven socket/process inventory with bounded queues and no
periodic hot-path procfs scans.

For release validation, capture both host CPU and pipeline health:

```bash
sudo pidstat -p "$(pidof serviceradar-netprobe)" 1 30
curl -s http://127.0.0.1:9417/metrics | grep -E 'netprobe_.*(drop|lag|cache|coalesce|raw)'
```

CPU below the fleet budget is not enough by itself. Also check that event drops are
not rising, queue lag is bounded, duplicate suppression is active, and attributed-flow
hit rate is not regressing.

### Read-only flow-attribution diagnostic sequence

Check the pipeline in order. A later stage cannot disprove a failure at an earlier
one, and a correlator log line is supporting evidence rather than the success gate.

1. On the agent host, record the running add-on version and start time, then verify
   that the bounded TCP stages advance after a controlled completed handshake:

   ```bash
   systemctl show serviceradar-netprobe -p ExecMainStartTimestamp -p MainPID
   curl -fsS http://127.0.0.1:9417/metrics | grep -E 'serviceradar_netprobe_attribution_(stage|records)_total'
   ```

   `program_attach` and `ring_reader` must be `ready`; a TCP record must reach
   `tuple_extraction=accepted` and `owner_resolution=hit`. An owner miss is counted
   but is not emitted as process attribution.

   Record the stimulus boundary and exact identity/tuple before querying the
   warehouse. Attribution requires StarRocks; without it core stores no
   observations and the EventWriter health reports
   `attribution_disabled: starrocks_required`. The examples below run in a MySQL
   client against the StarRocks Frontend and use session variables so an unrelated
   row cannot make a check pass (times are UTC):

   ```sql
   SET @stimulus_started_at = '2026-09-03 12:00:00';
   SET @agent_id = 'agent-example';
   SET @local_ip = '192.0.2.10';
   SET @local_port = 45678;
   SET @remote_ip = '198.51.100.20';
   SET @remote_port = 20000;
   SET @pid = 1234;
   ```

2. Require a fresh observation. Core publishes each admitted batch on
   `flows.attribution.observations` and EventWriter loads it into
   `flow_process_attribution_observations`; this query always returns a row,
   including an explicit zero count:

   ```sql
   SELECT count(*) AS fresh_tcp_observations,
          max(observed_at) AS newest_observed_at
   FROM serviceradar.flow_process_attribution_observations
   WHERE proto = 6
     AND observed_at >= @stimulus_started_at
     AND `partition` = 'default'
     AND agent_id = @agent_id
     AND local_ip = @local_ip
     AND local_port = @local_port
     AND remote_ip = @remote_ip
     AND remote_port = @remote_port
     AND pid = @pid;
   ```

   Zero here with a healthy agent points at the publish path: check the core log
   for `FlowAttribution observation publish failed` and the EventWriter consumer
   for the `FLOW_ATTRIBUTION_OBSERVATIONS` durable on the `flows` stream.

3. Only after step 2 is non-zero, verify that the newest-first 5,000-flow sample
   the correlator reads still contains an unattributed flow with that tuple:

   ```sql
   SELECT count(*) AS exact_or_reverse_tcp_candidates
   FROM (
     SELECT `time`, protocol_num, src_endpoint_ip, src_endpoint_port,
            dst_endpoint_ip, dst_endpoint_port
     FROM serviceradar.ocsf_network_activity
     WHERE `time` > DATE_SUB(UTC_TIMESTAMP(), INTERVAL 15 MINUTE)
       AND pid IS NULL
     ORDER BY `time` DESC, id DESC
     LIMIT 5000
   ) AS f
   WHERE f.protocol_num = 6
     AND f.`time` >= @stimulus_started_at
     AND ((f.src_endpoint_ip = @local_ip AND f.src_endpoint_port = @local_port
           AND f.dst_endpoint_ip = @remote_ip AND f.dst_endpoint_port = @remote_port)
       OR (f.src_endpoint_ip = @remote_ip AND f.src_endpoint_port = @remote_port
           AND f.dst_endpoint_ip = @local_ip AND f.dst_endpoint_port = @local_port));
   ```

   Zero here means the flow was already stamped, or is not in the bounded sample;
   for a flow that never matches, inspect wildcard, relaxed UDP, node-SNAT, or
   public-endpoint topology as appropriate rather than blaming the producer.

4. Finally, gate success on the stamped flow newer than the stimulus:

   ```sql
   SELECT count(*) AS attributed_tcp_flows,
          max(`time`) AS newest_attributed_flow
   FROM serviceradar.ocsf_network_activity
   WHERE protocol_num = 6
     AND `time` >= @stimulus_started_at
     AND agent_id = @agent_id
     AND pid = @pid
     AND ((src_endpoint_ip = @local_ip AND src_endpoint_port = @local_port
           AND dst_endpoint_ip = @remote_ip AND dst_endpoint_port = @remote_port)
       OR (src_endpoint_ip = @remote_ip AND src_endpoint_port = @remote_port
           AND dst_endpoint_ip = @local_ip AND dst_endpoint_port = @local_port))
     AND event_type = 'attributed_flow';
   ```

   A stamped-count log without this row is not success. Re-run the final query after
   the next correlator pass to catch partial or stale observations; see
   [No attributed flows](#no-attributed-flows) for normal and failure retry timing.

### Missing container or workload fields

`netprobe` can capture cgroup/container hints, but user-friendly pod, namespace,
container name, image, and cluster metadata come from the
[Workload Identity](./workload-identity.md) add-on. Verify that collector is active on
the same host and that upstream joins are receiving its metadata.

If a row has process attribution but no workload identity, check the container ID
first. A missing container ID usually means the process is host-level or cold metadata
enrichment has not found the cgroup yet. A present container ID with blank workload
fields usually points to Workload Identity collection or upstream join timing.

## Privacy and retention

`netprobe` does not store packet payloads by default. It emits metadata needed for
flow correlation, process attribution, passive evidence, and troubleshooting.

Raw attribution observations are kept in the StarRocks table
`flow_process_attribution_observations`, an append-only table partitioned by day.
They expire by whole partitions at the warehouse `attribution` retention (default
30 days, minimum 1 day), so no row-level delete job runs. Correlation itself only
needs the last 30 minutes; the longer default keeps observations available for
incident investigation ("which process talked to this address last week"). Lower
it when a deployment does not need that history.

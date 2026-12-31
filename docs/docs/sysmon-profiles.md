---
sidebar_position: 16
title: Sysmon Profiles
---

# Sysmon Profiles

Sysmon Profiles provide centralized management for system monitoring configuration across your ServiceRadar agents. Instead of manually configuring each agent, you can create profiles and assign them to devices or device groups using tags.

## Overview

The System Monitoring (sysmon) feature collects host metrics from your agents:
- **CPU**: Usage percentage, load averages, per-core statistics
- **Memory**: Total, used, available, swap usage
- **Disk**: Usage per mount point, read/write I/O
- **Network**: Interface statistics, bytes in/out
- **Processes**: Top processes by CPU/memory usage
- **Workloads (Linux cgroup v2)**: Per-service CPU, memory, disk I/O, and task counts

Process telemetry is diagnostic by default. It is published through the normal
JetStream/CNPG metric path so troubleshooting views and SRQL can use it, but
`sysmon.process` metrics are not default inputs for anomaly detection or
capacity planning. Those engines use lower-cardinality host, filesystem/disk,
interface, service health, and flow signals by default.

Sysmon Profiles let you control:
- Which metrics are collected
- How frequently samples are taken
- Which disk paths to monitor
- Alert thresholds for each metric type

## Network Interface Filtering

Network metrics exclude loopback and interfaces with host-internal
container, bridge, or overlay names, as well as generic `tun*` and `tap*`
interfaces. On Linux, Sysmon retains the counters of indexed virtual guest
ports attached to a bridge when the name identifies a guest and NIC slot,
such as `tap100i0` or `veth100i0`. These ports remain excluded from host
address and identity selection.
Routed tunnels such as WireGuard, GRE, SIT, IPIP, and Geneve remain eligible.
Physical and virtual uplinks
(including container `eth0` and SR-IOV VFs), bonds, VLANs, and external bridges
such as `vmbr0` and `br0` remain eligible; virtual classification alone does not
exclude an interface. Linux uses kernel interface classification as well as
names; other platforms rely on interface flags and names.

Sysmon's host IPv4 selection additionally excludes interfaces classified as
tunnels and requires an up interface and a global-unicast IPv4 address outside
`172.17.0.0/16`, `172.18.0.0/16`, and `172.19.0.0/16`. If none is found, it
falls back to the local address selected by a UDP dial.

## Accessing Sysmon Profiles

Navigate to **Settings -> Host Health** (`/settings/sysmon`) in the web UI
(catalog title: **Host Health**; this is the Sysmon Profiles surface).

## Profile Management

### Creating a Profile

1. Click **New Profile**
2. Fill in the profile settings:
   - **Name**: A descriptive name (e.g., "Production Servers", "Database Hosts")
   - **Sample Interval**: How often to collect metrics (e.g., "10s", "30s", "1m")
   - **Enabled Metrics**: Select which metrics to collect:
     - CPU metrics
     - Memory metrics
     - Disk metrics
     - Network metrics
     - Process list
     - Linux cgroup v2 workload metrics (optional roots, include/exclude patterns, and limit)
   - **Disk Paths**: Specify which mount points to monitor (e.g., `/`, `/var`, `/data`)
3. Enter a [Target Query](#profile-targeting-srql) and check the matching device count.
4. Click **Create Profile**.

### Editing a Profile

1. Click the edit icon. **Compiled Config Preview** shows the saved profile.
2. Modify the settings and review the target query. If the builder shows
   **Not applied**, it preserves the typed query until you click **Apply to query**
   to replace it with the builder filters.
3. Click **Save Changes**.

Settings accepts comma-separated lists for monitored and excluded mount points.
Leaving either field unchanged preserves its saved array, even if a path
contains a comma or a line break. Use the API or CLI to edit such paths
as JSON array entries.

### Deleting a Profile

1. Click the delete icon on the profile row
2. Confirm deletion

If a deleted profile was the only match for a device, that device becomes unassigned and sysmon collection is disabled until another profile matches.

## Profile Targeting (SRQL)

Profiles apply to devices based on their SRQL target query. When multiple profiles match, higher priority values win.

Use a device filter that Host Health can apply on each configuration refresh.

- `in:devices uid:"sr:00000000-0000-4000-8000-000000000001"` selects one device.
- `in:devices tags.role:database` matches a device tag.
- `in:devices hostname:%example%` matches a hostname containing `example`.
- `in:devices type:3` matches a numeric device type.

An empty target leaves the profile unassigned. Use `in:devices` alone only
when you intend to include every eligible device. The inclusion options
`include_inactive` and `include_retired` require a device filter. For example,
`in:devices agent_id:example-agent include_inactive:true` restricts the
selection to that agent.

A valid `sort:` or `order:` clause requires a device filter and does not
change which devices match. For example, `hostname:example sort:ip:asc`
selects the same devices as `hostname:example`. Malformed ordering clauses,
time ranges, limits and unsupported filters fail validation. Existing
unsupported selectors are skipped during assignment. Correct them before
re-enabling the profile.

### API and CLI

Every request requires an active user with `settings.sysmon_profiles.manage`.
Creating, updating and deleting profiles also require the `admin` role.

For CLI access, an administrator must append `sysmon.manage` to the allowed
scopes at `/settings/cli-auth`. Keep the default scope first. Request
`sysmon.manage` explicitly at login as shown in the
[CLI walkthrough](./cli-reference.md#sysmon-profile). It grants access only
to the profile routes below and must still be allowed at token exchange.

Send a bearer token to `/api/admin/sysmon-profiles`. Responses wrap the result
in `data`. For create and update, send a nonempty JSON object containing only
[writable settings](#profile-settings-reference). Omit response fields such
as `id`, `inserted_at` and `updated_at`.
Preview with `POST /preview` and a body containing only a nonblank `target_query`.
The returned `match_count` counts matching devices before priority or local
overrides. Check the intended device for fresh readings after deployment.

| Method | Relative path | Operation |
| --- | --- | --- |
| GET | collection | List profiles in priority order |
| POST | collection | Create a profile with a name and the desired fields |
| GET | `/:id` | Read a profile |
| PATCH | `/:id` | Change only the supplied fields, including `enabled` |
| DELETE | `/:id` | Remove the profile |

## Device Integration

### Viewing Effective Profile

On the device detail page, the **System Monitoring** section shows:
- **Effective Profile**: The profile currently in use
- **Assignment Source**: How the profile was applied (SRQL or unassigned)
- **Config Source**: Whether the agent is using remote config or local override

### Local Override Badge

The "Local Override" badge identifies a local source for the host settings.
A device using a gateway profile can still have local
[workload selectors](#workload-metrics-on-linux).

## SRQL Filtering

You can filter devices by sysmon profile and config source using SRQL:

```
# Find devices using a specific profile
sysmon_profile_id:abc123

# Find devices with local config override
config_source:local

# Find devices using remote config
config_source:remote

# Combine with other filters
type:Server AND config_source:local
```

## Configuration Resolution

On Linux and macOS the agent first looks for `sysmon.json` in `/etc/serviceradar` and,
on macOS, also in `/usr/local/etc/serviceradar`. It then checks the agent
config directory before falling back to cached settings or defaults.

The gateway evaluates SRQL profile targets in priority order, highest first.
If no profile matches, the gateway disables sysmon. Once applied, the gateway
configuration controls host settings, the master enable switch, and cgroup v2
workload collection when the profile enables `collect_cgroups`. Remote cgroup
settings are cached so restarts continue collecting until the next gateway sync.
When a remote profile leaves `collect_cgroups` off, a local `sysmon.json` file
with `collect_cgroups: true` continues to act as an optional node-local override,
and local-only selectors are never written into the cache.

## Profile Settings Reference

| Setting | Description | Example |
|---------|-------------|---------|
| `name` | Unique profile name, required on creation | `"Host health"` |
| `description` | Optional description | `"Storage host"` |
| `target_query` | [Device selector](#profile-targeting-srql), or `null` to unassign | `"in:devices hostname:example"` |
| `priority` | Integer from 0 to 100, highest evaluated first | `10` |
| `enabled` | Whether the profile participates in selection | `true` |
| `sample_interval` | How often to collect metrics | `"10s"`, `"1m"` |
| `collect_cpu` | Collect CPU metrics | `true` |
| `collect_memory` | Collect memory metrics | `true` |
| `collect_disk` | Collect disk metrics | `true` |
| `collect_network` | Collect network interface metrics | `false` |
| `collect_processes` | Collect process list | `false` |
| `process_limit` | Maximum processes retained per sample, an integer from `0` through `2147483647`. Use `0` for all processes. | `25` |
| `collect_cgroups` | Collect Linux cgroup v2 workload metrics (CPU, memory, disk I/O, tasks) | `false` |
| `cgroup_roots` | Up to 32 cleaned absolute directories under `/sys/fs/cgroup` (max 512 bytes each). Empty samples the root only. | `["/sys/fs/cgroup/system.slice"]` |
| `cgroup_include` | Up to 32 cleaned absolute glob patterns matching hierarchy paths | `["/system.slice/*.service"]` |
| `cgroup_exclude` | Up to 32 cleaned absolute glob patterns whose subtrees are pruned | `["/system.slice/example.service"]` |
| `cgroup_limit` | Maximum cgroups sampled per cycle, integer from `1` through `128` | `32` |
| `disk_paths` | Mount points to monitor | `["/", "/var", "/data"]` |
| `disk_exclude_paths` | Mount points to omit | `["/mnt/archive"]` |
| `thresholds` | JSON object with nonblank keys and string values. Dotted entries below represent keys inside this object. | `{"cpu_warning":"75"}` |
| `thresholds.cpu_warning` | CPU warning threshold (%) | `"75"` |
| `thresholds.cpu_critical` | CPU critical threshold (%) | `"90"` |
| `thresholds.memory_warning` | Memory warning threshold (%) | `"80"` |
| `thresholds.memory_critical` | Memory critical threshold (%) | `"95"` |

## Workload metrics on Linux

Enable sysmon for the agent and turn on **Collect Linux cgroup v2 workload
metrics** in **Settings -> Host Health** (`/settings/sysmon`), or set the same
fields through the `/api/admin/sysmon-profiles` REST API. Collection is off by
default.

When a remote profile enables `collect_cgroups`, its validated selectors are
pushed over gRPC and cached for restarts. Invalid remote selectors disable
cgroup collection with a warning log without affecting host metrics.

If a remote profile leaves `collect_cgroups` disabled, you can still supply a
node-local override by merging these keys into `/etc/serviceradar/sysmon.json`:

```json
{
  "collect_cgroups": true,
  "cgroup_roots": ["/sys/fs/cgroup/system.slice"],
  "cgroup_include": ["/system.slice/*.service"],
  "cgroup_exclude": ["/system.slice/example.service"],
  "cgroup_limit": 32
}
```

Omit any of these five settings to use its default. If you set any of them
to JSON `null`, the agent logs the field name and disables cgroup collection.
Enabled host metrics continue to be collected. Local-only selectors are never
persisted into the agent cache.

Each root, include or exclude list accepts up to 32 entries of at most
512 bytes each. Roots are absolute directories under `/sys/fs/cgroup`.
An empty root list selects only the hierarchy root. Explicit roots enable
subtree traversal. Patterns match hierarchy paths, where `*` stays within
one path segment. Exclusions prune entire subtrees. Avoid summing parent
and child usage because a parent can include its descendants.

The agent samples up to 32 groups by default and accepts a limit up to 128.
Discovery considers at most 1,024 directories and 2,048 entries per directory.
Narrow the roots if groups are missing. Check the agent log for invalid
selectors, an unavailable hierarchy or unreadable files. Missing optional
controller files are skipped silently. Host metrics continue when a workload
cannot be read.

The agent reads workload selectors at startup and checks for changes
[on each refresh](#config-changes-not-propagating), even if sysmon starts disabled.

### Docker hosts and NAS devices

On a Docker host, enable sysmon and configure
[Docker resource metrics](./workload-identity.md#optional-docker-resource-metrics)
in Workload Identity. Leave `collect_cgroups` off. Only the add-on needs Docker socket access.
When cgroup collection is enabled, sysmon ignores Docker snapshots.

Linux cgroup v2 workload resource metrics (`collect_cgroups`) are configured per
Sysmon Profile on **Settings -> Host Health** (`/settings/sysmon`). Docker
container resource metrics (`collect_docker_metrics`) are configured per
Workload Identity add-on profile or assignment on **Settings -> Agents -> Add-ons**
(`/settings/agents/addons`, backed by `addons/workload-identity/config.schema.json`),
not as a global toggle under `/api/v1/settings/runtime-features`.

The agent looks for `resource-metrics.json` beside the inventory snapshot.
Inventory alone does not supply resource readings. The file must be at most
1 MiB and contain at most 128 containers. Both the snapshot and each container
observation must be at most five minutes old when the agent reads the file.
The agent ignores future snapshots and rejects the entire file if any
observation is too old or later than snapshot completion. It uses each container's
original observation time and skips snapshots it already consumed during
the current run.

### Find a busy workload

Open the device's **Details** tab. **Workloads** appears only when the query
returns usable rows. A workload task count alone is enough, even if the agent
reports no host metrics. The table uses up to 4,096 recent points from the
last 15 minutes and shows up to 50 workloads,
ordered by CPU cores used. One fully occupied core reads as 1.00. Memory and
task count are the latest readings. Disk throughput and CPU require two samples
from the same instance within five minutes. A dash means the value is unavailable.
A restart, a counter decrease or a missing controller can leave a rate blank.

The authenticated `GET /api/devices/:uid/workloads` endpoint returns the same
summary in its `data` array. Unavailable values are `null`. Both device and
metrics read permissions are required. Workload labels describe
the observed device and never grant access.

Use SRQL to inspect the underlying series for one device. The tags identify
the cgroup path or container ID. Use `metadata.reset_anchor` to distinguish instances
and `metadata.raw_value` for the exact unsigned integer as a decimal string.

```text
in:timeseries_metrics uid:"sr:example-device" metric_type:"sysmon.workload" metric_name:"workload.cpu.usage_usec" time:last_15m limit:128
in:timeseries_metrics uid:"sr:example-device" metric_type:"sysmon.workload" metric_name:"workload.memory.current" time:last_15m limit:128
in:timeseries_metrics uid:"sr:example-device" metric_type:"sysmon.workload" metric_name:"workload.pids.current" time:last_15m limit:128
in:timeseries_metrics uid:"sr:example-device" metric_type:"sysmon.workload" metric_name:("workload.io.rbytes","workload.io.wbytes") time:last_15m limit:128
```

## Best Practices

1. **Create a baseline profile** - Use a catch-all SRQL query (e.g., `in:devices`) if you want default monitoring

2. **Use tags for scalability** - Instead of assigning profiles to individual devices, use tags:
   - `environment:production` -> High-frequency monitoring
   - `role:database` -> Include disk I/O metrics
   - `tier:frontend` -> Skip process collection

3. **Set appropriate intervals**:
   - Production critical systems: 5-10 seconds
   - Standard servers: 30 seconds
   - Development/staging: 60 seconds

4. **Monitor only what you need** - Disable unnecessary collectors:
   - Disable process collection if you don't need it (reduces payload size)
   - Keep `process_limit` bounded unless you are intentionally debugging every process
   - Do not use process collection as a capacity-planning signal; it is meant for diagnostics
   - Enable network metrics on hypervisors when you need host and guest-port
     counters for [topology link traffic](./network-topology.md#link-traffic)

5. **Prefer profiles for host settings** - Local settings are harder to audit
   at scale. Reserve local host settings for air-gapped networks or compliance
   requirements. See [Configuration Resolution](#configuration-resolution) for how
   local workload selectors interact with gateway profiles.

## Troubleshooting

### Profile Not Applied

1. Check the device's effective profile in the detail page
2. Verify the profile SRQL query matches the device
3. Check the [Local Override badge](#local-override-badge) to identify the source of the host settings
4. Verify the agent has the `sysmon` capability

### Metrics Not Appearing

1. Confirm the profile has `enabled: true`
2. Check that the specific collector is enabled (e.g., `collect_cpu: true`)
3. Verify the agent is connected and reporting status
4. Check agent logs for sysmon-related errors

### Process Metrics Missing

1. Confirm the profile has `collect_processes: true` and the agent has reloaded its config
2. Run an SRQL query to confirm data is present:

```
in:process_metrics device_id:"<device_uid>" time:last_24h sort:timestamp:desc limit:10
```

3. Use the [SRQL compatibility and retention guidance](./srql-language-reference.md#aggregation-with-stats)
   to interpret missing history. Query through SRQL so the configured telemetry
   backend is selected; the retired dedicated table is not a data source.

### Config Changes Not Propagating

Agents check for configuration updates every 5 minutes (with jitter). To force an update:
1. Restart the agent
2. Or wait for the next refresh cycle (up to ~5.5 minutes)

## Related documentation

Host CPU/memory/disk metrics are Sysmon. Passive packet observation, device
fingerprints, and NetFlow-to-process joins are a different policy surface:
[Visibility Profiles](./visibility-profiles.md) plus the
[netprobe](./netprobe.md) add-on.

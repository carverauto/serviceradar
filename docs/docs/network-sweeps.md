---
sidebar_position: 14
title: Network Sweeps
---

# Network Sweeps

Network sweeps let you define scheduled scans against device inventories and
explicit IP targets. Sweeps are configured in the Web UI under Settings > Networks.

Sweeps are active scans. They are not [Visibility Profiles](./visibility-profiles.md),
which configure passive host-side fingerprinting, DPI, and flow attribution on
enrolled agents.

## Sweep Groups

Sweep groups are the primary unit of configuration. Each group includes:

- **Name and description**: Human-friendly identifiers.
- **Schedule**: Interval (e.g., `15m`, `1h`) or cron expression.
- **Targets**:
  - **Target criteria** (matches devices from inventory)
  - **Static targets** (CIDR, IP, or IP range strings)
- **Add newly found hosts to inventory**: Whether hosts that answer inside the
  static targets are added as new devices (see
  [Adding New Devices](#adding-new-devices)).
- **Scanner profile** (optional): Base ports/modes/timeouts.
- **Overrides**: Group-specific settings that override the profile.
- **Partition / agent assignment**: Choose the target-device partition and
  which agents receive the sweep.
- **Enabled toggle**: Disable a group without deleting it.
- **Emit availability events**: Publish `device.unavailable` and
  `device.available` transition events when this group decides a device's
  merged availability. Enabling it on a group also turns on deployment-wide
  **Device Availability Events**.

### Device Availability Events

The **Device Availability Events** panel at the top of the **Sweep Groups** tab
controls the deployment-wide toggle for `device.unavailable` and
`device.available` transition events (from sweeps, hypervisors, or agents).
Sweep-decided transitions also require **Emit availability events** on the
sweep group. Creating a group with **Emit availability events** enabled, or
turning it on for an existing group, automatically enables the deployment
toggle; unrelated edits to an already-emitting group preserve an explicit
deployment mute. When one or more sweep groups emit availability events while
the deployment toggle is off, the panel displays a warning banner.

### Deleting a Group

Use the group's delete button in Settings > Networks and review the confirmation.
It names the recorded execution count, or states that there are no recorded
executions. Confirming removes the group, its executions, and their per-host
results. Long-term coverage rollups are kept. Disable the group instead if you
want to stop scheduled scans while keeping its execution history subject to
normal retention.

If deletion is refused, the UI identifies authorization failures or a group
that no longer exists. For other failures, it directs you to the server log;
ask an administrator to inspect the corresponding sweep-group deletion error.

### Agent Assignment

Sweep groups support two assignment modes:

- **All eligible agents in this partition** sends the group to every eligible
  agent in the group's target-device partition. This is stored as an empty
  `agent_ids` list.
- **Selected agents** sends the group only to the fixed, non-empty set of agent
  UIDs chosen by the operator. A selected agent may have a control session in a
  different partition from the target devices; this supports isolation and
  cross-partition scanning without changing the group's device partition.

The selected-agent picker searches by name or UID and loads at most 50 rows at
a time with server-side pagination. Online status, control-session partition,
and reported sweep capability are advisory context in the picker. They do not
silently remove an existing assignment. If a previously selected UID no longer
resolves, the picker retains and displays the raw UID as unavailable so an
operator can remove it deliberately.

Scheduled delivery uses the stored UID assignment. **Run now** additionally
requires a unique live, sweep-capable control session for each selected agent.
Reachable agents still receive their commands when other selected agents are
offline or fail dispatch; the result reports successful command IDs and each
per-agent failure as a partial outcome. It never falls back to the group's
device partition for an unresolved selected agent.

### Last Run and Missed Sweeps

`last_run_at` is a group-level timestamp for the latest execution report
received from any eligible agent in All mode or any selected agent in Selected
mode. One member's report can therefore keep the group-level missed-sweep check
current. It does not prove that every assigned member ran or reported; inspect
the per-agent execution history to determine member coverage.

Missed-sweep diagnostics include the canonical `agent_ids` array. An empty
array means All mode; a non-empty array is the exact selected subset.

### Rolling Upgrade Compatibility

The assignment migration is additive and runs before array-aware application
pods start during a normal hooked Helm upgrade. Multi-agent selection is
enabled immediately after the upgrade; there is no manual cutover or feature
flag. During the typical 10-30 second rolling overlap, an old pod sees All as
the legacy nil scalar or a multi-agent subset as its first selected UID. This
is deliberately fail-narrow: an old pod may temporarily deliver to one member
of the subset, but it cannot broaden the job to unselected agents.

The legacy scalar column, synchronization trigger, and partial index remain in
place for rollback compatibility. They are removed only in a later deprecation
release after no supported current or rollback binary depends on them. If Helm
migration hooks are disabled, apply the migration externally before rolling
the application pods.

## Scanner Profiles

Profiles define reusable scan settings:

- **Ports**: List of TCP ports to scan.
- **Sweep modes**: One or more of the supported modes (see below).
- **Concurrency**: Parallel scan worker count.
- **Timeout**: Per-target scan timeout.
- **Scan timeout**: Total wall-clock limit for a single sweep execution (e.g.
  `10m`, `1h`). When a sweep reaches this limit it is marked `cancelled` rather
  than `completed`. Unset means no clamp beyond the default 20-minute fallback
  built into the agent.

Groups can either reference a profile or define settings inline.

### Sweep Modes

The agent runs these sweep modes:

- **`tcp`**: SYN scanning. Fast, but raw SYN packets break upstream connection
  tracking. Tune rate limits and apply conntrack mitigation before scaling it up
  — see [SYN Scanner Tuning and Conntrack Mitigation](./syn-scanner-tuning.md).
- **`tcp_connect`**: Full TCP connect scanning. Slower than SYN, but completes
  the handshake so it is conntrack-safe and works without raw-socket privileges.
- **`icmp`**: ICMP echo (ping) sweeps for host reachability. The sweep scanner
  needs raw ICMP sockets (`CAP_NET_RAW` or root).
- **`mtr`**: Traces the path to each target with MTR. The agent derives one
  trace per target address from the group (at most 256 per group; a network
  larger than the remaining budget is skipped) and runs them only while it holds
  the `serviceradar.mtr.scheduled_trace` grant, publishing them as scheduled
  trace edge records rather than under the sweep lease. Groups on a cron
  schedule or an interval under 5 minutes get no traces, and each skip is
  logged by the agent. `mtr` adds no checks to the sweep itself, so an
  `mtr`-only group is not eligible for a sweep lease.

An agent probes its ICMP sockets once at startup. If it cannot open raw ICMP
sockets it reports `icmp.unavailable`, and core leaves the `icmp` mode out of
that agent's compiled sweep config. If it cannot open any ICMP socket for
traceroute it reports `mtr.unavailable`, and core leaves the `mtr` sweep mode
out. A group that has no modes left is not sent to that agent. An agent that
reports neither marker still receives every mode. The agent detail page
explains each marker.

## Target Criteria Syntax

Target criteria is a DSL that matches device fields. Criteria are expressed as a map
of `field -> operator`.

Supported operators include:

- `eq`, `neq`
- `in`, `not_in`
- `contains`, `not_contains`
- `starts_with`, `ends_with`
- `in_cidr`, `not_in_cidr`
- `in_range` (IPv4 ranges like `10.0.0.1-10.0.0.50`)
- `has_any`, `has_all` (tag operators)
- `gt`, `gte`, `lt`, `lte`
- `is_null`, `is_not_null`

### Examples

Match devices by tags:

```json
{
  "tags": {"has_any": ["critical", "env=prod"]}
}
```

Match devices by IP range:

```json
{
  "ip": {"in_cidr": "10.0.0.0/8"}
}
```

Match devices by discovery source and hostname prefix:

```json
{
  "discovery_sources": {"contains": "sweep"},
  "hostname": {"starts_with": "edge-"}
}
```

Combine criteria (all conditions must match):

```json
{
  "tags": {"has_all": ["env=prod", "tier=edge"]},
  "ip": {"in_range": "10.0.1.1-10.0.1.50"}
}
```

### Static Targets

Static targets are always included in the sweep, regardless of criteria matches:

```json
["10.0.0.0/24", "192.168.1.10", "10.0.2.1-10.0.2.25"]
```

Each entry is a CIDR, a single IP, or a `first-last` range, IPv4 or IPv6:

- A range is inclusive. The agent sweeps every address from the first to the
  last, both ends included. An IPv4 CIDR skips its network and broadcast
  addresses.
- Spaces around the dash are allowed.
- An IPv6 range may hold at most 100,000 addresses, the same limit as an IPv6
  CIDR.
- Saving a group, updating its static targets, or adding targets drops an
  entry that lies entirely inside another and keeps the outer entry's text.
  The saved list is ordered by address family, then starting address, then
  wider entries before narrower ones. A pair that overlaps only in part is
  refused, as is an entry that cannot be read and an IPv6 prefix shorter than
  `/65`. The error is on the static targets field.
- The agent skips an entry it cannot read and logs a warning that names the
  entry and the reason.

### Adding New Devices

A sweep can add the hosts it finds to inventory, but only from its static
targets:

- A host that answers inside the group's static targets and has no device in
  inventory becomes a new provisional device while **Add newly found hosts to
  inventory** is on. The setting is on by default.
- Hosts selected by the target criteria (the device query) never create
  devices. They were devices when the agent's sweep config compiled, so if no
  device holds that address any more, it was deleted or moved since. The result
  is recorded without a device rather than bringing back a bare copy.
- A host at the address of a device that someone deleted does not become a new
  device, and the deleted device does not come back. See
  [Deleted Devices That a Sweep Still Finds](#deleted-devices-that-a-sweep-still-finds).
- Turn the setting off for a group that should watch its static targets
  without adding to inventory.

A result recorded without a device still counts toward the run's host totals.

### Deleted Devices That a Sweep Still Finds

A device that someone deletes stays deleted until someone restores it. When a
sweep, discovery job, integration, plugin or agent finds it again,
ServiceRadar records what found it and when. A sweep records a sighting only
when the address answers.

On **Devices**, open **Deleted, still seen** to review devices with at least
one unacknowledged sighting. Each device counts once. Devices whose reporting
agent is online appear first, followed by the others in order of most recent
sighting. Each row shows who deleted the device, what still finds it, and how
the reported hostname and MAC differ from the device's own.

For discovery and camera plugins, the list shows the package name and agent
and links to the package when you can view it. During a rollout, the link
points to the package currently assigned to that agent.

Upgrade the polling agent to identify the job for all built-in discovery
reports. Older agents can appear under their own name alone. If a later
report identifies a job or plugin assignment, the original sighting keeps
its reference and the new observer appears alongside it.

A sweep group's page counts devices with an unacknowledged sighting from that
group. Select a nonzero count to filter the list to those devices. You still
see reports from all their observers. The deleted device's own page also
shows every sighting, including acknowledged ones.

| Action | Effect | Permission |
| --- | --- | --- |
| **Restore** | Returns the device to inventory, clears its sightings and reactivates cameras retired by the deletion. Cameras removed separately stay removed. If reactivation fails, the device stays deleted and retains its sightings. | `devices.update` |
| **Add as new device** | Adds a separate device at the reported address and acknowledges the deleted device's current sightings. The deleted device stays deleted. Later sweeps update the new device. | `devices.create` |
| **Keep deleted** | Acknowledges the device's current sightings and leaves it deleted. | `devices.update` |

**Kept deleted** lists devices whose sightings are all acknowledged, including
those for which you chose **Add as new device**. If only these devices remain,
**Devices** links directly to **Kept deleted**. A new observer or a change in
reported hostname or MAC returns the device to **Still seen** and the count.

Viewing the list requires `devices.view`. The actions require the fleet-wide
permissions listed above.

For the same list, counts and actions over HTTP, see the **Devices** section
of the [API specification](/api/). To query individual reports, use
[`in:deleted_device_sightings`](./srql-language-reference.md#deleted_device_sightings).

## Running Scans Panel

The Running Scans panel in Settings > Networks shows every sweep execution that
is currently in progress. Each card displays the group name, elapsed time, host
counts, and a **Cancel** button for operators with the `networks.sweeps.run`
permission (the same permission that gates **Run now**).

### Cancelling a Running Scan

Clicking **Cancel** shows a confirmation prompt. Confirming does two things, in
this order:

1. Closes the execution record with a failed status. The error message records
   who cancelled it (`cancelled by <login email>`), matching the format used in
   the audit history. The update is filtered on `status == running`, so a scan
   that completed between the click and the write keeps its completed state; the
   panel reports it is no longer running.
2. Sends `sweep.cancel_group` to that execution's own agent to stop any in-flight
   scan. Agents advertise the `sweep_cancel` capability when they support this
   command. An agent that does not, or that is offline, is not sent the command;
   the run stays closed and the flash message explains why the agent was not
   stopped.

The run is always closed first. Results the agent sends before it receives the
stop command do not reopen a closed execution.

### What "running" means

Core creates an execution when the first result chunk of a completed agent sweep
arrives. It closes the execution once every data chunk of the sweep has arrived,
in any order, and either the final chunk or the agent's cancel marker has been
seen: as cancelled if any chunk or the marker reports a cancellation, otherwise
as completed. A stuck running execution is usually caused by lost chunk
delivery, not an agent still scanning; the stale-execution sweeper closes it. The cancel command
stops whatever scan of that group the agent has in flight; if none is running,
the agent reports that nothing was cancelled. Scheduled sweeps continue at their
normal interval.

## Execution Notes

- Target criteria are evaluated when configs are compiled.
- A device matched by target criteria is swept at its primary IP and at up to
  8 of its active IP aliases (`confirmed` and `updated` ahead of `detected`;
  configurable with `:sweep_max_alias_targets_per_device`). Stale aliases,
  aliases whose `last_seen_at` is older than 30 days (configurable with the
  `:serviceradar_core` application setting `:sweep_alias_max_age_days`, a positive
  integer), interface addresses, addresses another live
  device in the partition holds as its primary IP, and aliases another live
  device in the partition sighted more recently (lowest device id on a tie) are
  not swept.
- A result for an alias older than that window, from a group that still covers
  the address, counts for the device only when the address answered.
- When several devices hold an address, its result counts for a live one: a
  device holding it as a confirmed alias seen within that window, then the device
  whose primary IP it is, then a device holding it as a detected alias seen within
  the window, then an older alias (confirmed ahead of detected). When no live
  device holds the address, the device deleted from it most recently decides, and
  the sweep adds no new device. If the address answers, the sweep can restore a
  device that was deleted automatically. It never restores one that a person
  deleted, and an address that is down restores nothing. Only an answered probe
  confirms a detected alias, and only one held by a live device. ICMP and SNMP metrics
  attributed by target address follow the same order, so a device's sweep result
  and its ICMP readings land on the same device. Event device correlation, which
  keys alerts and findings to a device, considers only confirmed aliases and
  primary IPs.
- Sweep results update device availability and discovery metadata. When one
  agent sweeps a device at several addresses, the device is available from that
  agent if any address answered in the sweep, whatever order the results arrive in.
- If a live device's identity changes before the sweep updates its status, the
  sweep looks up the address again once. A merge can redirect the result to the
  surviving device. If the identity changes again, the sweep skips that update.
- When a device responds as available to an assigned agent on a swept address
  in a strictly stronger address fitness class than its stored primary IP (for
  example, a usable IPv4 address over a stored link-local address or no primary
  IP) and no other live device in the same partition owns that address, the
  sweep promotes it as the device's primary IP (`ip_source = 'sweep'`).
  Same-class addresses (such as two usable IPv4 addresses on a multi-homed host)
  are never swapped.
- Large result sets are split by the agent into several edge records, each within
  the record size bound.

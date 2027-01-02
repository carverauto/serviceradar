---
title: Discovery Guide
---

# Discovery Guide

Discovery keeps the registry aligned with real-world infrastructure. Use Mapper for SNMP discovery and Sync for external inventory sources.

## Mapper Overview

- SNMP-first discovery engine with scheduled jobs.
- Runs inside `serviceradar-agent` and is configured via Settings → Networks → Discovery.
- Writes interface observations into `discovered_interfaces` (timeseries, 3-day retention) and topology into `mapper_topology_links` (then projects into the topology graph; see [Network Topology](./network-topology.md)).
- Supports provider API discovery alongside SNMP for selected platforms, including UniFi and MikroTik RouterOS.

Each job's discovery mode is delivered to the agent: SNMP (`snmp`), API (`api`),
or both (`snmp_api`). For scoped SNMP credentials and credential failures, see
[Mapper target credentials](./credentials.md#mapper-target-credentials).

During SNMP hardware discovery, Mapper collects up to 4,096 values per
table walk. Each column in a row counts separately. Mapper discards
truncated tables except for the single-column CPU load walk
(`hrProcessorLoad`), which keeps the first 4,096 readings.
Truncation warnings in the agent logs include the target IP and root OID.

Mapper discards all readings from a failed walk, even if earlier pages
succeeded. A protocol error, an empty response, or an invalid or
non-increasing OID can cause a walk to fail. `NoSuchName` in SNMPv1 and
`EndOfMibView` in SNMPv2c and SNMPv3 mark normal completion.

If the physical inventory or Cisco threshold walk fails or exceeds the
limit, Mapper skips entity sensor readings for that poll to avoid clearing
alarms with incomplete data. If only the Cisco sensor value walk is
incomplete, Mapper still applies Cisco thresholds to matching standard
ENTITY-SENSOR-MIB readings.

### Switching inventory and Subnet Explorer

During SNMP topology discovery, Mapper also polls supported switching and
[routing](./bgp-routing.md#routing-control-plane) tables. Open `/vlans` to
compare VLANs across devices. The matrix counts each learned MAC once per
VLAN across switches. On a device, use **L2 Switching** to inspect
VLANs, spanning tree ports, ARP/NDP and forwarding database (FDB) entries.
Interface badges identify link aggregation group (LAG) membership.

Snapshots have per-device row limits. An incomplete or truncated table
cannot establish that a missing entry has disappeared. Pruning requires
a completed poll of that table and an entry older than the default 24-hour TTL.
When a poll omits a VLAN or L2VPN service's MAC count, the inventory retains
the previous count. A new row defaults to zero until a count is available.

Open `/subnets` to explore IPv4 and IPv6 prefixes from the latest device
configurations. Utilization compares addresses observed on interfaces, in
ARP/NDP tables or on routing peers with the usable host count. IPv4 network
and broadcast addresses are excluded for prefixes through `/30`. All addresses
count as usable for IPv4 `/31` and `/32` and for IPv6. An unobserved address
may still be in use. Trace an IP or MAC to see matching neighbor
records and the VLANs and switchports listed for that MAC in the FDB.
An IPv6 link-local address can match multiple neighbors on the same device.
In the [trace API response](./api-reference.md#routing-and-switching-inventory),
check `if_name` and `vrf` in each `arp_entries` record before tracing the
corresponding MAC to a switchport.

### Polling a Mapper job

The gRPC `StartDiscovery` call returns a discovery ID when the Mapper accepts
the job. The job continues after the call ends. Use that ID with `GetStatus`
to track the job and with `GetDiscoveryResults` to retrieve its results.

If a queued job is canceled, its canceled result is available immediately.
For a running job, the status reports cancellation immediately, but the
results call reports that the job is still active until outstanding work
finishes. Retry the results call to retrieve the canceled job's partial
observations.

## Discovery Types

- **Mapper SNMP Discovery** – populates inventory, interfaces, and topology.
- **Inventory Imports** – feed NetBox/CMDB sources through embedded Sync.
- **Sweep Jobs** – use Sync + Mapper for sweep-style coverage.

## Getting Started

1. Configure integrations in the UI.
2. Onboard a sync-capable agent.
3. Verify updates flow through DIRE into inventory.

## Select discovery targets

In **Settings > Networks > Discovery**, create or edit a mapper job. Choose
the partition and collector that can reach your targets. Under **Discovery
targets**, use either input or combine them.

- **Manual seeds** accepts IP addresses and networks separated by commas or
  newlines. For example, enter `192.0.2.8` and `198.51.100.0/28`. The collector
  does not resolve hostnames. It skips them and runs the remaining seeds.
- **SRQL query** selects inventory records. Use `in:devices` to select devices
  or `in:agents status:connected` to select the hosts of connected agents.
  Filters without an entity select devices. Result limits and aggregations
  are unsupported because discovery evaluates every matching page.

The query adds only usable, unambiguous primary IP addresses of active devices
in the job's partition. Agent matches use their linked devices and exclude
superseded agents. The job runs on its configured collector or an eligible
collector in the partition.

Choose **Preview targets** to see the combined seed count, a sample of seeds,
and counts for SRQL matches, duplicates, and skipped matches. Preview uses the
unsaved inputs and lists reasons for exclusions without saving or starting a
scan. Counts are before network expansion and recursive discovery. For
example, preview can exclude a device whose primary IP is a broadcast address
for a subnet recorded on that device.

Core schedules query-driven jobs and evaluates the selector again at each
scheduled run and when you choose **Run now**. The collector needs an active
connection to receive the run. A successful query with no eligible matches
uses the manual seeds alone. If the combined list is empty, core skips the
run. If any page fails or the combined list is too large, core sends no run
command. Preview, save, and dispatch check that the encoded JSON result,
including the seeds, job name, and identifiers, fits in 64 KiB. Check the job
error in the Discovery list.
For a size error, narrow the query or split the job. The next scheduled run
tries again.

The selection determines where discovery starts. The existing recursion
settings determine how far it continues. Sweep promotions continue to use
only the addresses they promote.

Clearing the query returns the job to its collector schedule. An enabled job
needs at least one manual IP address or network before you can clear its query.
The same requirement applies when enabling a paused job without a query.
Use positive durations such as `24h` or `15m`. Query-driven jobs require an
interval equal to a whole number of seconds.

If the editor reports that the job changed after you opened it, reload it and
reapply your edits to the current settings, seeds, and controller bindings.

## Supported Devices for Enriched Discovery

Mapper discovers and enriches any SNMP-capable device. For selected platforms it
also queries the vendor's native API to add identity, interface, and topology
detail beyond what SNMP alone provides.

| Source | Devices | What it adds |
| --- | --- | --- |
| SNMP / LLDP / CDP | Any SNMP-capable device — Cisco, Juniper, Arista, Aruba, and others | Baseline inventory, interfaces, and L2/L3 topology |
| MikroTik RouterOS API | MikroTik routers and switches | Device identity, full interface inventory, bridge/VLAN context, neighbor evidence — see below |
| Ubiquiti UniFi API | UniFi controllers and managed devices | Site and device inventory with port-level topology |
| Proxmox VE API | Proxmox VE hypervisors | Guest and host inventory — see [Proxmox VE](./proxmox.md) |

SNMP, LLDP, and CDP remain the universal baseline and are authoritative wherever
they provide stronger interface attribution than vendor-API data.

Mapper interprets each LLDP chassis and port identifier using its own subtype.
Mapper formats a six-byte identifier as a MAC address when its subtype declares
a MAC address or is missing. For other identifiers, Mapper publishes invalid
UTF-8 and values containing a NUL byte as `base64:` followed by the standard
Base64 encoding of the original bytes.

Text with an explicit non-MAC subtype retains its whitespace and spelling,
including MAC-shaped text. For other text, Mapper trims surrounding whitespace.
If the text as it would be published starts with `base64:`, Mapper encodes the
original bytes to distinguish it from an encoded binary identifier. Topology
observations leave the target MAC field empty for chassis IDs with an explicit
non-MAC subtype and for chassis IDs encoded with `base64:`.

Mapper keeps the first usable management IPv4 address for each exact LLDP
neighbor row and ignores addresses with no matching row.

If no device ID, chassis MAC, or address resolves a topology neighbor,
Mapper looks for the full system name in the discovery partition. It tries
the first label only if the full name has no match. Mapper accepts a name
only when it identifies exactly one canonical device.
If multiple devices match, Mapper leaves `neighbor_device_id` unset, records
`neighbor_resolution_reason` as `ambiguous_name` in the link metadata, and
skips device promotion for that sighting.

When a topology link reports a local interface index without a name, Mapper
uses interface observations from that device in the same discovery job. It
prefers an exact device ID. Address fallback requires unambiguous ownership
and respects any known device ID. A native interface name takes precedence
over generated names.
Completed job results reflect interface observations collected during
recursion as well as the initial scan. If equally strong names disagree,
the completed link retains the index without an inferred name. Mapper
preserves any explicit name on the link.

For neighbors eligible for recursive discovery, Mapper uses an explicit
management IPv4 address when available. When Mapper must infer the address,
ambiguous aliases cannot select a target.

Need enriched API discovery for a platform that is not listed? Open a request on
the [ServiceRadar repository](https://github.com/carverauto/serviceradar/issues)
so it can be prioritized.

## UniFi API Discovery

See [UniFi Network credentials](./credentials.md#unifi-network) for setting up
a controller key or an agent-scoped rule for a Mapper discovery job.

The mapper queries each selected controller for site-wide inventory once per
applicable discovery phase, regardless of the number of SNMP seeds. An API
authentication failure does not trigger retries for individual seeds. When SNMP
discovery is enabled, it still polls its configured seeds independently.

When LLDP is unavailable or a device detail request fails, the mapper can still
publish an uplink reported in the site inventory if that inventory identifies the
upstream device.

When the same controller reports a gateway more than once with the same MAC and
device ID, the mapper can promote a reported public IPv4 address over a private
primary. The published gateway retains the private address as an alias.

For controller client attachments, Mapper preserves explicit device IDs and
registered MAC ownership. If several devices in the observation partition claim
the same unregistered MAC, Mapper attaches the client only when exactly one
claimant also has the reported address as its primary IP. This selection
leaves the device records intact.

## MikroTik RouterOS API Discovery

ServiceRadar can query MikroTik RouterOS directly from the edge agent by using the RouterOS REST API over HTTP(S). The current implementation is read-only and is intended to improve device identity, interface coverage, and topology evidence without replacing SNMP where SNMP remains stronger.

### Setup Requirements

- RouterOS must expose the REST API at `http(s)://<router>/rest`.
- In ServiceRadar, RouterOS controller URLs are normalized to the `/rest` base path automatically, so either `https://192.168.88.1` or `https://192.168.88.1/rest` is accepted.
- ServiceRadar uses HTTP Basic authentication from the agent to the router.
- Prefer `https` with `www-ssl` enabled on RouterOS. Use `insecure_skip_verify` only for lab or bootstrap scenarios.
- Restrict management-plane reachability so only the agent network can reach the RouterOS API.

### Phase 1 Coverage

- Device identity: hostname, RouterOS version, vendor, model/board, serial number, architecture
- Interface inventory: physical, bridge, VLAN, bonding, loopback, and tunnel-style interfaces exposed by RouterOS
- L2/L3 context: bridge-port membership, bridge VLAN membership, and interface IP addresses
- Neighbor evidence: best-effort RouterOS neighbor data when available

### Scope And Limits

- The integration is read-only. ServiceRadar does not push config, execute commands, or manage RouterOS state.
- REST resource coverage varies by RouterOS version. Unsupported endpoints degrade to partial discovery rather than failing the full mapper run.
- SNMP, LLDP, and CDP remain authoritative when they provide stronger interface attribution than RouterOS neighbor data.

### Validating RouterOS API Discovery

After enabling RouterOS API discovery against a router, confirm the data lands in
the registry. Look in the device's detail view, or query the platform tables for
the device, and check the following:

1. `ocsf_devices.os` includes `RouterOS` name/version data.
2. `ocsf_devices.hw_info` includes serial and architecture when the router exposes them.
3. `discovered_interfaces.metadata->>'source'` shows `mikrotik-api` on RouterOS-derived interfaces.
4. `mapper_topology_links` contains `mikrotik-api-neighbor` evidence if the router exposes neighbor data.

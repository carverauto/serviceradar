---
title: SNMP Ingest Guide
---

# SNMP Ingest Guide

Simple Network Management Protocol (SNMP) polling remains the fastest way to populate ServiceRadar with device inventory and health metrics. Use this guide alongside the detailed [Device Configuration Reference](./device-configuration.md#snmp-configuration) to standardize credentials, access, and polling strategy.

SNMP polling is an **embedded service inside the ServiceRadar agent** — not a separate gateway component. Each agent runs its own SNMP poller and reaches monitored devices directly. Deploy agents close to the network gear you want to poll. See [Embedded Agent SNMP](#embedded-agent-snmp) below for configuration details.

## Prepare Agents

1. Ensure each agent can reach its monitored devices on UDP 161 (and that devices can reach the trap collector on UDP 162 if you plan to receive traps).
2. [Create and bind an SNMP credential](./credentials.md#snmp) so agents can refresh secrets without redeploys.
3. Map device targets to the correct SNMP profile. The [sync runtime guide](./sync.md) explains how to seed targets programmatically.

## Define Credentials

- **SNMPv2c** – use unique read-only community strings per device class; avoid `public` or `private`.
- **SNMPv3** - prefer `authPriv` with SHA-256 and AES-256 where devices allow.
- Rotate secrets quarterly in **Credentials**.

## Build Polling Plans

- Start with 60-second intervals for critical devices and 5-minute intervals for access-layer gear.
- Group OIDs into logical bundles (interfaces, CPU/memory, trap status) to minimize round trips.
- For three-phase UPS and PDU readings, choose the matching built-in Power template (UPS-MIB RFC 1628, APC PowerNet, Eaton XUPS, Vertiv/Liebert, or Raritan PDU2). Check recent samples with `in:power_metrics time:last_1h`.
- Track historical polls with [SRQL timeseries queries](./srql-language-reference.md#timeseries_metrics) for long-term trend analysis on the configured telemetry backend.

## Enable Traps

Traps complement polling by pushing urgent events:

1. Configure devices to send traps to the ServiceRadar trap collector address on UDP 162.
2. Make the trap listener reachable only from trusted device networks, for example through a private `LoadBalancer`, private `NodePort`, VPN-routed service, or Docker Compose port mapping. Keep the actual collector address in private operations material; see [Kubernetes External Ingestion](./kubernetes-ingestion.md).
3. Confirm delivery with `tcpdump` or `kubectl logs` on the trap receiver pod.

Trapd allows 500 ms from the first inform in a batch for a JetStream
acknowledgement. If the deadline expires, it spools the same compressed OTLP
bytes and message ID for replay. A full or failed spool leaves the inform
unanswered so the device can retry.

Helm uses `emptyDir` by default. That queue survives container restarts in
the same pod. Trapd waits for JetStream to confirm delivery before answering
an inform. Pod replacement can discard queued traps.

For a durable queue, set `trapd.existingClaim` to a dedicated writable PVC
and `trapd.replicaCount` to `1`. The chart uses `Recreate` to keep a single
writer. Allow for a gap in UDP reception during pod replacement. Compose
mounts the named `trapd-data` volume. With persistent storage, trapd can
answer an inform after syncing both the file and its directory. Set
`TRAPD_SPOOL_PERSISTENT=true` on standalone installations only when the
state directory survives replacement of the receiver.

**trapd security:** trapd's gRPC interface supports a `SecurityMode` of `mtls` (the default) or `none`. When `grpc_listen_addr` is set, `none` is rejected — the gRPC endpoint must use `mtls`. The default gRPC health/listener address is `0.0.0.0:50043`. Keep the trap UDP port (162) and the gRPC port restricted to trusted networks.

## Trap Processing Pipeline

1. The receiver translates each notification with its MIB catalog. It omits the
   community string in the packet header and any forwarded community varbind.
2. Trapd publishes zstd-compressed OTLP protobuf batches on
   `traps.snmp.v1.<partition>.b<block>`. Core owns the bounded `SNMP_TRAPS`
   work queue and creates it on enrolled leaves with a trap collector. If
   bundle provisioning fails, an unblocked managed trapd on the same site
   still qualifies unless its package is revoked. The hub sources stored
   batches through JetStream. The leaf link denies raw trap forwarding.
   A full queue refuses new batches. Trapd retries from its bounded local spool.
3. The Rust telemetry writer checks the schema, decodes the partition from the
   subject and resolves the sender against confirmed device addresses. It
   writes log rows to StarRocks when enabled and to CNPG otherwise.

## Previously stored communities

The upgrade schedules one background job to mask historical SNMP communities
in CNPG and, when enabled, StarRocks. It waits until all connected Core nodes
support the repair and the one-hour grace period has passed. New traps keep
using the binary pipeline described above.

SRQL masks trap communities in logs, promoted events, refused-community
messages and alert grouping fields even when optional redaction is off.
This includes serialized traps embedded in text and identifiable copies
within the same result row. The cleanup leaves configured device credentials
intact.

The job replaces communities and identifiable copies with `[REDACTED]` in
logs, events, alerts, notifications and saved action records. It also masks
grouping keys and regenerates affected delivery keys when possible. A changed
historical document may have other credentials masked as on the log page.

The job checks pending alert inputs and rule state without rewriting them,
including snapshots created after the grace period from queued traps.
The evaluator keeps the original group key and values to match and recover
incidents. It saves masked fields separately so later alerts and history
can reuse them.

Displayed group values, alert messages, templates and diagnostic samples
combine masks from all matching group fields, even inside nested JSON.
When phrases overlap, masking the shorter phrase does not prevent a match
on the longer one. If the evaluator can identify the community boundaries,
it can also recognize partially masked copies. Otherwise, it looks for the
complete original phrase. Individual words alone do not identify a copy.

The job counts a snapshot as unchecked if its group key or
values still contain the original text for a masked field.
Remaining copies and trap data the job cannot verify prevent a clean result.

Pending actions can receive masked trap text in event and alert fields
and in template inputs such as `note` and `reason`. A matching phrase alone
does not change unrelated command arguments or BGP communities.

Review saved queries and rules that matched `attributes.snmp.community`.
The job leaves those filters unchanged.

Watch the Core logs for the result.

- `SNMP community scrub waits` means the job is waiting for nodes or a store
  to be ready, or retrying a read of the StarRocks migration ledger, alert
  rules or notification routes. Repeated timeouts on these reads end the
  job with incomplete coverage. A page timeout triggers a smaller retry
  when possible.
- `SNMP community scrub is not finished` means some rows could not be
  written. The job tries again in a day.
- `SNMP community scrub finished` requires a full verification pass with no
  remaining matches or unchecked rows.
- `SNMP community scrub ended` reports incomplete work. Check the failed
  read or review the counts of unwritten and unchecked rows. Unchecked
  results include skipped ranges, oversized text and truncated copies that
  cannot be classified safely without the original trap.

Masking is permanent. Rolling the migration back cancels only pending work.
The job cannot change backups, exports or messages already sent. When
communities may have been exposed, rotate the affected credentials.

## Trap rules

Create log alert or promotion rules using the source `snmp` and fields such as
`attributes.snmp.trap.oid`. Inspect a stored log to see the names and varbinds
available from your MIB catalog. Trap severity is determined during translation.
The syslog Zen editor has no role in trap processing.

The web UI uses the active MIB catalog to display trap names on promoted
events and alerts, including device views and dashboard alerts. If only a
prefix matches, the name keeps the remaining numeric suffix. Unresolved OIDs
stay numeric. If a promotion rule replaces the original trap message,
the event keeps the rule's wording. In notification previews and delivery
history, hover over a translated title to read the stored title. The
notification action page shows both titles when they differ.

Use stored values for filters, rules and silences. Display names do not
change API responses or notification routing. Device metadata and enrichment
rules show known names above the numeric Object ID or prefix used for matching.

## Validate collection

Open **Devices**, select the device and choose **SNMP**. The tab shows
the latest stored values for the device, even if it has no interfaces.
IF-MIB port counters stay under **Interfaces**. **Refresh** reads the stored
observations without starting a new walk. A recent reading does not confirm
that the latest poll succeeded.

The tab groups each page by matching the base OID to a built-in
[OID template](#oid-templates). Unmatched readings appear under **Other**.
Even a custom profile can collect a built-in OID. Check the profile shown
with the reading to identify its source.

A scalar has an empty index. Each table reading shows its full index, so
drives with indexes `2.1` and `2.10` stay distinct. Use the API response or run either CLI
with `--json` to read the exact stored `value` without display formatting.

For supported tables, a row label comes from the matching string name column.
Both readings must be recent, come from the same device, profile and row, and
be collected less than one polling interval and less than 30 seconds apart.

Current `device_snmp_facts` snapshots omit the `scale` and `delta` settings
used when the agent collected each value. Even for a known OID, the current
profile cannot tell you whether the agent scaled the reading or reported a
change since the previous poll. The tab and CLIs show the stored value, and
JSON returns `null` for `unit`, `state` and `capacity_bytes`. Calculating
volume capacity requires both the count and the matching allocation unit
in their original units.

The timestamp shows when the agent collected the value. A value is stale
after two intervals of the source profile. A disabled profile or
an unknown interval is shown separately. If the tab is empty, confirm that
the agent has received a profile with a matching credential and selected
OIDs, then wait for a polling interval. An absent reading does not prove that
the device lacks the sensor.

The tab and API require both `devices.view` and `observability.metrics.view`.
For CLI access, an administrator must enable CLI login and add `snmp.read`
to **Allowed scopes** at `/settings/cli-auth`. Keep any other grants needed
by existing clients. Then log in with that scope and replace the example URL
and device UID with your own.

```sh
serviceradar-cli auth login --instance https://monitor.example.org --scope snmp.read
serviceradar-cli devices snmp --instance https://monitor.example.org --uid sr:example --page 1 --json
```

You can also run `srctl devices snmp` with the same flags and saved login.
Follow the [JavaScript companion setup](./cli-reference.md#javascript-companion)
so `srctl` can find the command.

An authenticated `GET /api/devices/{uid}/snmp?page=1` returns up to 50
observations in `data`. The API and both CLIs accept pages 1 through 100000
and default to page 1. Advance the page while `pagination.has_more` is true.
Use `oid` for the full instance, `base_oid` for its normalized object and
`oid_index` for the row. When present, `value` and derived `capacity_bytes`
are strings to preserve large integers. Use `data_type` to distinguish
numeric readings from text such as `"001"`. Treat missing metadata as
unknown. The `snmp.read` scope grants access only to this read route and
cannot start a walk or change a profile.

## Embedded Agent SNMP

ServiceRadar agents can poll SNMP targets directly without a separate gateway component. This embedded SNMP capability allows for distributed monitoring where agents deployed close to network devices can collect metrics locally.

### Configuration

The embedded SNMP service is configured through SNMP Profiles in the ServiceRadar UI. Navigate to **Settings → SNMP Profiles** to manage your configuration.

#### SNMP Profiles

Profiles define the monitoring parameters and can be targeted to specific devices using SRQL queries:

| Field | Description |
|-------|-------------|
| Name | Display name for the profile |
| Target Query | SRQL query to match devices (e.g., `in:devices hostname:router-*`) |
| Priority | Higher priority profiles are evaluated first when multiple profiles match |
| Enabled | Enable/disable the profile |
| Poll Interval | How often to poll targets (seconds) |
| Timeout | SNMP request timeout (seconds) |
| Retries | Number of retry attempts on failure |

#### SNMP Targets

For a new profile, use **Target Query** and [OID Templates](#oid-templates).
Existing manual targets continue to work. Their fields are listed below.

| Field | Description |
|-------|-------------|
| Name | Display name for the target |
| Host | IP address or hostname of the SNMP device |
| Port | SNMP port (default: 161) |
| Version | SNMP version: v1, v2c, or v3 |

**SNMPv2c Configuration:**
- Community: The SNMP community string

**SNMPv3 Configuration:**
- Username: SNMPv3 username
- Security Level: noAuthNoPriv, authNoPriv, or authPriv
- Auth Protocol: MD5, SHA (SHA-1), SHA-224, SHA-256, SHA-384 or SHA-512
- Auth Password: Authentication password
- Priv Protocol: DES, AES (AES-128), AES-192, AES-256, AES-192-C or AES-256-C. The `-C` options are the Cisco key-extension variants: they derive the privacy key differently from plain AES-192/AES-256, so pick the one the device is configured with.
- Priv Password: Privacy password

#### OID Configuration

In the custom template and target editors, choose **Add OID** to enter an OID
manually. In the target editor, **Use Template** opens the
[template browser](#oid-templates). Choose **Add** to bring in the template's
OIDs, skipping those already in the target form.

When the MIB catalog finds a match, the editor shows the object name and
instance above the numeric OID. This label leaves your metric **Name** unchanged.
If only a prefix matches, the editor still shows that label. You can edit
unresolved OIDs, and users with `settings.snmp_mibs.manage` can choose
**Upload a MIB to resolve this OID** to open the upload page in a new tab.

| Field | Description |
|-------|-------------|
| OID | The SNMP OID string (e.g., `.1.3.6.1.2.1.1.3.0`) |
| Name | Human-readable name for the metric |
| Type | Choose Gauge, Counter, String or TimeTicks for new OIDs. If a template OID already uses Integer, the editor keeps it selected until you choose another type. |
| Mode | Use GET for a single instance or Walk for a table column |
| Scale | Multiplier to apply to the value (custom templates only) |
| Calculate delta | Calculate rate of change (for counters) |

### OID Templates

A profile polls the devices its target query selects with the OIDs of the
templates it lists. A profile with a target query and no OIDs polls only its
explicit targets; see [Profiles With No OIDs](#profiles-with-no-oids).

On the **SNMP Profiles** list, choose **OID Templates** to browse templates.
Search filters names and descriptions within the selected tab and ignores case.
Built-in templates are read-only. If you can manage templates, choose
**Create editable copy** to open the **Custom** tab with your copy, or choose
**New Template** on that tab to start from scratch.

**Standard (MIB-II / IF-MIB):** built in to every install, under the same ids
everywhere, and selectable in a profile's **OID Templates** list. Interface
OIDs are table columns, so they are walked: each interface becomes its own
series.
- System Uptime: sysUpTime (seconds). Polled by the default profile.
- Interface Counters: ifHCInOctets, ifHCOutOctets, ifHCInUcastPkts,
  ifHCOutUcastPkts, ifInErrors, ifOutErrors, ifInDiscards, ifOutDiscards,
  ifOperStatus. Polled by the default profile. SNMPv1-only devices have no
  64-bit counters; use Interface Statistics for them.
- Interface Statistics (32-bit): ifInOctets, ifOutOctets, ifOperStatus,
  ifSpeed, ifAdminStatus, ifInErrors, ifOutErrors. On SNMPv2c/v3 targets, the
  agent automatically upgrades configured 32-bit IF-MIB interface counters to
  their 64-bit `ifXTable` equivalents when supported and falls back to 32-bit
  otherwise.
- High-Capacity Interface Statistics: ifHCInOctets, ifHCOutOctets,
  ifHCInUcastPkts, ifHCOutUcastPkts, ifHighSpeed
- System Information: sysDescr, sysUpTime, sysName, sysLocation, sysContact
- IP, TCP and SNMP Statistics: scalar MIB-II counters

For [hardware health](./device-configuration.md#optical-and-hardware-health),
select templates that match the tables your devices expose.

- **Hardware Entity Inventory** walks ENTITY-MIB for chassis and module
  inventory. **Environmental & Optical Sensors** reads ENTITY-SENSOR-MIB.
- **Host Resources (CPU & Storage)** polls HOST-RESOURCES-MIB.
- Cisco **Optical DOM & Entity Sensors** reads sensor values, operational
  status and any warning and alarm thresholds the device reports.
- Juniper **Optical Transceiver DOM** polls RX and TX power, laser bias
  current, temperature and voltage. For per-port RX history, query
  `transceiver.rx_power_dbm` grouped by `if_index`.
- Arista **Hardware Utilization & TCAM** tracks forwarding resource usage.

**Synology DSM**

Select Synology templates in a profile's **OID Templates** list. Scope the
profile to the NAS devices you want to monitor and select a matching SNMPv3
credential and agent. The default profile stays unchanged. You can collect
these metrics without a DSM Web API account or a ServiceRadar installation
on the NAS.

| Start with | What to look for |
| --- | --- |
| NAS Health, Memory and Swap | CPU, memory, swap, temperature, fans, power and DSM state |
| Drive Health, RAID and Pools | Bad sectors, retries, drive wear, pool state, spare count and capacity |
| Volume Capacity | Multiply the size or used units by the allocation unit from the same storage row to get bytes |
| Drive I/O, Volume I/O | Read and write counters, utilization and latency |
| Standard System Uptime and Interface Counters | Uptime, traffic, discards, errors and link state |

Use an agent that supports Counter64 values as gauges. Older agents skip
RAID free and total capacity and raw 64-bit SMART readings. Chart these
values as levels because they can decrease.

Add optional groups only when the device supports them.

- **Physical Ports**, **Service Usage**, **SMB Performance** and **NFS
  Performance** cover port speed, client counts and protocol activity.
  Zero clients can mean an idle service. The NFS template includes share names.
- **Drive SMART Attributes** can produce many rows. Increasing a profile's poll
  interval applies to every template in that profile, so weigh that tradeoff
  against faster health and capacity polling before attaching it. **SSD Cache**
  and **iSCSI LUN Performance** cover cache efficiency and storage workload.
  The iSCSI template includes LUN names.
- **Expansion Units**, **UPS** and **High Availability** cover additional
  hardware and cluster state.

The [Synology MIB guide](https://global.download.synology.com/download/Document/Software/DeveloperGuide/Firmware/DSM/All/enu/Synology_DiskStation_MIB_Guide.pdf)
lists the numeric status codes and units. Support varies by DSM release, model
and enabled services. Missing readings are unknown. Each column walk has a
10-second budget. The agent checks the deadline when it receives a row, so an
in-flight request and its retries can extend the walk. The limit is 128 rows
per column, 512 for NFS and iSCSI, and 1024 for SMART. Check for truncation
before assuming a row is absent.

The remaining vendor templates are available in the template browser.

**Cisco:**
- CPU/Memory: cpmCPUTotal5sec, cpmCPUTotal1min, ciscoMemoryPoolUsed
- Environment: ciscoEnvMonTemperatureValue, ciscoEnvMonFanState
- BGP: cbgpPeerState, cbgpPeerPrefixAccepted

**Juniper:**
- CPU/Memory: jnxOperatingCPU, jnxOperatingBuffer, jnxOperatingMemory
- Environment: jnxOperatingTemp, jnxOperatingState

**Arista:**
- Environment: aristaEnvMonTempValue, aristaEnvMonFanState

### Control Plane Delivery Compatibility

Core automatically shares repeated OID lists when an agent advertises
`snmp-config-shared-oids:v1`. This reduces configuration payload size without
changing the OIDs polled or requiring changes to profiles or templates.

Ship and roll out the Go agent support before deploying the core change that
activates shared delivery. Agents without the capability continue receiving the
legacy inline format with byte-for-byte compatible protobuf encoding. Upgraded
agents accept both formats. Unknown formats and malformed shared OID references
are rejected before replacing the running SNMP configuration, so existing
polling continues.

### Local Configuration Override

Agents can use a local configuration file that overrides control plane settings:

```json
// /etc/serviceradar/snmp.json
{
  "enabled": true,
  "targets": [
    {
      "name": "local-router",
      "host": "192.168.1.1",
      "port": 161,
      "version": "v2c",
      "community": "private",
      "poll_interval_seconds": 30,
      "timeout_seconds": 5,
      "retries": 2,
      "oids": [
        {
          "oid": ".1.3.6.1.2.1.1.3.0",
          "name": "sysUpTime",
          "data_type": "timeticks"
        }
      ]
    }
  ]
}
```

Local configuration takes precedence over remote profiles, allowing site-specific overrides.

### SRQL-Based Targeting

Use SRQL queries to automatically apply SNMP profiles to matching devices:

```
# Match all routers
in:devices hostname:router-*

# Match devices with specific tags
in:devices tags.role:network

# Match devices by type
in:devices type:Router

# Combine conditions
in:devices hostname:%core% type:Switch
```

The profile with the highest priority that matches a device is used. If no targeting profile matches, the default profile (if one exists) is applied.

### Polling Across Agents

Within a partition, agents using the same profile divide the work. Core
assigns each polling host to one agent, keeping explicit targets and query
results that use the same management address together. If credential requirements
leave no single agent able to poll every target on a host, core instead
assigns distinct polling addresses separately. Targets with the same
host still share one agent, even when the spelling differs only in case.
Different profiles make independent assignments, so avoid overlapping
their targets.

Core normally chooses among online agents that advertise SNMP support.
Pinning a profile restricts the pool to the listed agents. When several
agents qualify, core checks credential metadata, including agent-scoped
rules, and prefers the device's assigned agent when eligible. If only one agent
has a usable rule and the fallback credential is incomplete, that agent
polls the device even if another agent discovered it. Only the owner
loads credentials for the target. If there is no shared eligible
preference, core uses a stable hash to select the owner.

When agents connect or disconnect, core refreshes SNMP configuration in
the affected partition. Make sure potential replacement agents can reach
the targets. If the online list is empty or unavailable, core uses the
pinned list or, for an unpinned profile, the requesting agent alone.

The duplicate polling warning applies only when core compiles without an
agent ID and the profile has targets with IDs and multiple pinned agents.

### Target Limit Per Profile

Before dividing the work, core checks the full profile against each agent's
limit (10,000 targets by default). Adding agents does not raise the limit.
Core counts every device the target query matches plus each explicit target
with at least one OID, even if fewer targets make it into the final config.
Core keeps explicit targets without OIDs but excludes them from polling and
the count.

A profile over the limit is refused, not cut down to the limit:

- **When you create or update it.** The save fails with a message that names
  the profile, the agent, the count and the limit. Disabling the profile is
  always allowed.
- **When it is compiled for an agent.** A profile that is over the limit at
  compile time compiles to zero targets, so that agent stops SNMP polling for
  the profile, and the rest of the agent's configuration is delivered as usual.
  Core logs a warning and emits the
  `[:serviceradar, :snmp, :target_limit_exceeded]` telemetry event with the
  profile, the agent, the count and the limit.
- **In Settings.** The profile list marks the profile **Too many targets**,
  with the same message.

Some changes are not checked when they are saved, and succeed even when they
put a profile over the limit:

- inventory growing after the profile was saved;
- making a profile the default profile;
- adding or editing an explicit target on a profile, or giving one its first
  OID.

After any of these, the next compile contributes no targets for that profile
until it is back under the limit. The **Too many targets** badge and the core
warning are the signal.

Counting stops one past the limit, so a reported count of 10,001 means "more
than 10,000".

To fix a refused profile, narrow its target query or split it into several
profiles pinned to different agents.

The limit is a setting, not a Helm value. It is the `snmp_max_targets` column
of `platform.edge_pipeline_settings`, read for the agent, then its partition,
then the global row, with 10,000 as the default when none sets it. There is no
settings page for it yet; an administrator sets it through the
`ServiceRadar.Edge.PipelineSetting` resource. Saving a profile and the Settings
list do not know an agent's partition, so they apply the agent and global
settings only; a compile applies all three.

The default is a conservative choice, not a measured agent limit. Each target
is its own collector on the agent and nothing in the agent caps their number.
10,000 matches the default already used for add-on profile targets, and keeps
one profile's configuration near 3 MB.

### Profiles With No OIDs

A profile whose target query selects devices while its OID templates name no
OID compiles no target for those devices. It is reported, not refused:

- **When it is compiled for an agent.** Core emits the
  `[:serviceradar, :snmp, :profile_without_oids]` telemetry event with the
  profile and the agent on every such compile, and logs a warning when the
  condition starts or the target query changes.
- **In Settings.** The profile list marks the profile **No OIDs**.

Saving such a profile is allowed, because a template can be deleted or emptied
after the profile is saved. To fix it, attach an OID template, such as the
built-in Interface Counters.

### Conflicting OID Definitions

An OID is the same with or without its leading dot. Several definitions of one
OID that agree in name, data type, scale, delta and walk settings are polled
once. Definitions that differ in any of these are refused, because picking one
would silently drop the other. Nothing is changed or deleted:

- **In an explicit target.** That target is not polled until one definition of
  the OID is left. The profile's other targets are polled as usual.
- **In the templates attached to a profile.** The devices its target query
  selects are not polled through it. Its explicit targets are. The profile list
  marks the profile **Conflicting OIDs**. Hover over the warning to see the
  numeric OID and counter names. When the MIB catalog resolves the OID, the
  object name appears above those details.
- **On the interface page.** A metric selection on such a target is rejected
  with the same message. Turning collection off still works.

When compiling for an agent, core emits the
`[:serviceradar, :snmp, :ambiguous_oid]` telemetry event and logs a warning
when the conflict starts or changes.

### Default Profile Templates

The default profile references System Uptime and Interface Counters. An
upgrade attaches them to a default profile that lists no template, and leaves
a default profile that lists any template alone. Check the default profile's
target query before upgrading: from then on it polls every device the query
selects.

### Monitoring Agent SNMP Status

The agent runs in push mode: it does not expose an HTTP status endpoint. SNMP service status is reported over the agent's gRPC interface and surfaced in the ServiceRadar UI and core API. For direct inspection, check the agent logs:

```bash
# View agent logs for SNMP activity
kubectl logs -f deploy/serviceradar-agent | grep -i snmp
```

Reported SNMP status includes:
- Whether SNMP is enabled
- Number of active targets
- Config source (remote, local file, or cached)
- Config hash for change detection

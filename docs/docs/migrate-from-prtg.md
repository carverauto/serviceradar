---
title: Migrate from PRTG to ServiceRadar
description: Technical migration guide for teams moving from Paessler PRTG Network Monitor to ServiceRadar, including concept mapping, honest feature gaps, deployment commands, CSV import, SNMP setup, alerting, and SRQL parity checks.
---

# Migrate from PRTG to ServiceRadar

ServiceRadar is an Apache-2.0 open-source network management, IT observability, and security analytics platform that runs self-hosted on Docker Compose or Kubernetes, or as a managed cloud service. This guide helps teams migrating from Paessler PRTG Network Monitor map sensors, probes, libraries, maps, and notifications onto ServiceRadar equivalents without per-sensor licensing limits. It covers what maps cleanly, what does not map directly, and the ordered steps to reach verified telemetry parity before retiring PRTG.

## At a glance

- **License**: Apache-2.0 (self-hosted core, no per-sensor, per-device, or per-camera fees)
- **Install command (Docker Compose)**:

  ```bash
  git clone https://github.com/carverauto/serviceradar.git
  cd serviceradar
  export APP_TAG=<published-release-tag>
  docker compose pull
  docker compose up -d
  docker compose logs config-updater | grep "Password:"
  ```

- **Install command (Helm OCI)**:

  ```bash
  helm show chart oci://ghcr.io/carverauto/charts/serviceradar | grep '^version'
  helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
    --version <chart-version> \
    -n serviceradar --create-namespace \
    -f my-values.yaml
  ```

- **Supported protocols**: SNMP v1/v2c/v3 (polling, MIB-translated traps, live SNMP Walk), ICMP/TCP sweeps, NetFlow/sFlow/IPFIX, BGP/BMP, Syslog, OpenTelemetry (OTLP logs/traces/metrics), mDNS/LLDP/CDP discovery, passive IT/IoT/OT DPI (`netprobe`), Wasm plugins, RTSP/WebRTC camera VMS/NVR
- **Hosted Cloud & commercial support**: [ServiceRadar Cloud](https://serviceradar.cloud/solutions/hosted-serviceradar-cloud) and [Request a demo](https://serviceradar.cloud/request-demo)

## Concept and feature mapping

| Capability | PRTG concept | ServiceRadar equivalent |
| --- | --- | --- |
| Devices & inventory | Device tree organized under Root, Groups, and Devices; manual add or CSV import | Unified inventory (`in:devices`) with **+ Add Device** CSV import, [Network Sweeps](./network-sweeps.md), [NetBox](./netbox.md)/[Armis](./armis.md)/[Proxmox VE](./proxmox.md)/[Kubernetes](./kubernetes-ingestion.md) sync, device groups, and [DIRE identity deduplication](./dire-identity-model.md) |
| Remote polling | Windows-based Remote Probes reporting to Core Server | Distributed Linux edge agents (`serviceradar-agent`) running embedded SNMP polling, sweeps, discovery, and Wasm plugins, pushing outbound over mTLS gRPC to `agent-gateway` |
| Discovery | Auto-Discovery groups using ping, SNMP, and port scans | Scheduled [Network Sweeps](./network-sweeps.md) (ICMP, TCP SYN, TCP connect, MTR), [Mapper discovery](./discovery.md) (SNMP/LLDP/CDP plus MikroTik RouterOS and UniFi APIs), and passive mDNS / host DPI via [`netprobe`](./netprobe.md) |
| SNMP polling, traps & MIBs | SNMP Custom, SNMP Traffic, and SNMP Trap Receiver sensors; Paessler MIB Importer | [SNMP Profiles](./snmp.md) with SRQL device targeting, built-in and custom OID templates, CNPG-encrypted credential rules, `serviceradar-trapd` (UDP 162), shipped and operator-uploaded MIB catalogs (`/settings/snmp/mibs`), MIB Browser and live SNMP Walk (`/diagnostics/mibs`) |
| Interfaces & flow telemetry | SNMP Traffic sensors and NetFlow/sFlow/IPFIX/jFlow sensors | SNMP interface counter polling (auto-upgraded to 64-bit `ifXTable` on v2c/v3) plus dedicated Rust flow collector for NetFlow v5/v9, sFlow, and IPFIX over TLS/TCP backed by StarRocks (`in:flows`, `in:attributed_flows`) -- see [NetFlow](./netflow.md) |
| Alerts & notifications | Sensor thresholds (Warning/Error), state triggers, notification templates, and schedules | [Rule Builder](./rule-builder.md) (`/settings/rules`) for Zen log normalization, log promotion, and stateful alert rules; [Anomaly Engine](./anomaly-engine.md) for stateful episode detection; [Notifications](./notifications.md) with escalation policies, schedules, silences, auditable Delivery Log, and native Discord, Slack, email, and webhook providers (plus declarative HTTP providers like PagerDuty, Opsgenie, Teams, and Mattermost) |
| Users, SSO & RBAC | User groups, read/write/full access flags, Active Directory/LDAP or SAML | Local accounts, [OIDC SSO](./auth-configuration.md), [Group Permission Mapping](./group-permission-mapping.md), four built-in roles (`viewer`, `helpdesk`, `operator`, `admin`), custom role profiles, and scoped device-group grants -- see [Roles & Permissions](./rbac-and-roles.md) |
| Dashboards & APIs | PRTG Maps, sunburst/tree views, PRTG HTTP API | Built-in Phoenix LiveView operational views, [SRQL explorer](./srql-language-reference.md), custom React modules via the [Dashboard SDK](./dashboard-sdk.md), REST/JSON:API endpoints ([API Reference](./api-reference.md)), and an optional [MCP server](./mcp-integration.md) |

## What does not map directly -- and practical workarounds

PRTG includes Windows-specific probes and hundreds of pre-built sensor types that do not have one-to-one drop-in replacements in ServiceRadar. Plan for these gaps before cutting over:

- **WMI, Performance Counter, and Windows Remote Probe sensors**: ServiceRadar's core server and edge agents run on Linux. It does not ship a Windows Remote Probe service or native WMI/WinRM polling sensors. **Workaround**: Deploy OpenTelemetry Collector on Windows hosts to export metrics and Event Logs over OTLP to ServiceRadar ([OpenTelemetry](./otel.md)), or monitor Windows hosts externally via SNMP, ICMP/TCP sweeps, and syslog forwarding.
- **PRTG sensor-per-check catalog (SQL, Exchange, AD, SharePoint, VMware SOAP, REST Custom)**: ServiceRadar does not bundle vendor-specific sensor wizards for every enterprise application protocol. **Workaround**: Use [OpenTelemetry](./otel.md) receivers and exporters for databases and applications, [Proxmox VE](./proxmox.md) for Proxmox hypervisors, or write sandboxed checks using [Wasm Plugins](./wasm-plugins.md) (Go/Rust compiled to `wasm32-wasi`).
- **PRTG Maps (drag-and-drop canvas) and EXE/Script sensors**: ServiceRadar does not provide a freeform pixel-coordinate map designer or execute arbitrary host EXE/PowerShell scripts directly from the server. **Workaround**: Use the auto-generated L2/L3 [Network Topology](./network-topology.md) graph for link diagrams, self-authored dashboards or the [Dashboard SDK](./dashboard-sdk.md) for custom NOC views, and [Wasm Plugins](./wasm-plugins.md) or [Ansible](./ansible.md) (via AWX/AAP) for custom check logic and remediation.
- **Sensor inheritance tree (Root -> Probe -> Group -> Device -> Sensor)**: PRTG cascades schedules, credentials, and thresholds down a strict hierarchy. ServiceRadar decouples these concerns using SRQL target queries on SNMP Profiles, Sweep Groups, and Credential Rules. **Workaround**: Express group-level inheritance using device tags (for example `tags.site:west` or `tags.role:core`) and attach SRQL rules such as `in:devices tags.role:core` to each profile.
- **Native jFlow / Packet Sniffer sensors**: The Rust flow collector supports NetFlow v5/v9, sFlow, and IPFIX (v10 over mutually authenticated TLS/TCP recommended), not raw inline packet-sniffer sensors inside the Windows UI. **Workaround**: Export NetFlow/IPFIX/sFlow from routers and switches to `serviceradar-flow-collector`, and deploy the Linux [`netprobe`](./netprobe.md) add-on where you need passive host-level socket attribution, DPI, or fingerprinting.

## Step-by-step migration workflow

### Step 1: Deploy ServiceRadar

Start a self-hosted instance with Docker Compose or Helm, or provision a workspace on [ServiceRadar Cloud](https://serviceradar.cloud/solutions/hosted-serviceradar-cloud) using the [Cloud Quickstart](./cloud-quickstart.md).

For a full Docker Compose stack that includes SNMP trap ingestion (`trapd`), NetFlow/sFlow/IPFIX (`flow-collector`), BMP, and the StarRocks warehouse required for flow storage:

```bash
git clone https://github.com/carverauto/serviceradar.git
cd serviceradar
export APP_TAG=<published-release-tag>
# Set STARROCKS_ROOT_PASSWORD in .env before starting the starrocks profile
STARROCKS_ENABLED=true docker compose --profile starrocks --profile network-ingest up -d
docker compose logs config-updater | grep "Password:"
```

Sign in at `http://localhost` with `root@localhost` and the generated password. If you only need device inventory, ICMP/TCP sweeps, SNMP polling, syslog, and OpenTelemetry without flow analytics, omit `--profile starrocks` and `STARROCKS_ENABLED=true`.

For Kubernetes, install the OCI chart (see [Helm Configuration](./helm-configuration.md) for `analytics.starrocks.enabled` and HA values):

```bash
helm show chart oci://ghcr.io/carverauto/charts/serviceradar | grep '^version'
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> \
  -n serviceradar --create-namespace \
  -f my-values.yaml
```

If you monitor segmented networks or remote sites that PRTG previously covered with Remote Probes, deploy a Linux `serviceradar-agent` in each segment using the [Edge Agent Onboarding](./edge-agent-onboarding.md) workflow.

### Step 2: Configure encrypted credentials, SNMP profiles, and sweep groups

ServiceRadar stores device and integration credentials encrypted in CNPG rather than plaintext config files or environment variables.

1. Open **Settings -> System -> Security -> Credentials and Rules** (`/settings/networks/credentials`) and create SNMP credentials (prefer SNMPv3 `authPriv` with SHA-256 and AES-256 where supported).
2. Create scoped credential rules binding each credential to provider `snmp`, purpose `snmp_monitoring`, an agent scope, and an SRQL target query (for example `in:devices tags.role:network`). See [Credential Management](./credentials.md).
3. Open **Settings -> SNMP Profiles** (`/settings/snmp`) and configure polling intervals (for example 60s for core gear, 300s for access switches), target queries, and OID templates (such as **System Uptime** and **Interface Counters**). If your PRTG setup relies on custom vendor MIBs, upload them at **Settings -> SNMP MIB Uploads** (`/settings/snmp/mibs`) and inspect OIDs in **MIB Browser** (`/diagnostics/mibs`).
4. Open **Settings -> Networks** (`/settings/networks`) and create sweep groups for ICMP and TCP reachability checks matching your PRTG ping/port sensor schedules.

### Step 3: Import or discover devices

Export your PRTG device list (for example via the PRTG CSV/API export for `device`, `host`, `group`, and `tags`) and choose one or more ingestion paths:

- **CSV import**: On **Devices**, click **+ Add Device** and switch to **CSV** mode. Provide at least `hostname` or `ip` per row, plus optional columns such as `name`, `mac`, `vendor_name`, `model`, `zone`, `partition`, `type`, `device_groups`, `tags`, and `metadata`. Example:

  ```csv
  name,hostname,ip,type,vendor_name,tags,device_groups
  core-rtr-01,core-rtr-01.example,192.0.2.10,Router,Cisco,role=core;site=west,Region West / Core
  access-sw-02,access-sw-02.example,192.0.2.20,Switch,Juniper,role=access;site=west,Region West / Access
  edge-fw-01,edge-fw-01.example,198.51.100.1,Firewall,Arista,role=edge;site=east,Region East / Perimeter
  ```

- **Active sweeps**: Add static CIDRs such as `192.0.2.0/24` to a sweep group with **Add newly found hosts to inventory** enabled.
- **SNMP Mapper discovery**: Create a job in **Settings -> Networks -> Discovery** (`/settings/networks/discovery`) seeded with core router IPs or an `in:devices` SRQL query to populate interfaces and LLDP/CDP topology links.
- **External inventory sync**: If PRTG mirrored NetBox, Armis, or Proxmox, connect those sources directly ([NetBox](./netbox.md), [Armis](./armis.md), [Proxmox VE](./proxmox.md)). [DIRE](./dire-identity-model.md) deduplicates records across sources using strong identifiers such as serial numbers and hardware MACs.

### Step 4: Recreate alerts and notification channels

Run ServiceRadar alerts in parallel with PRTG while tuning thresholds.

1. Open **Settings -> Notifications** (`/settings/notifications`) and create channels under **Channels** for your destinations (native `slack`, `discord`, `webhook`, or `email`, or declarative providers such as `pagerduty`, `opsgenie`, and `teams`). Configure SMTP under **Settings -> Mail** first if using email on a self-hosted instance.
2. Create an escalation policy and at least one enabled route under **Routes and Escalation**. Remember that an alert without a matching route records `no_matching_route` in the **Delivery Log**.
3. Open **Settings -> Rules** (`/settings/rules`) to review syslog normalization and [trap rules](./snmp.md#trap-rules), define **Log Promotion Rules** to convert matching traps/syslog into OCSF events, and add **Stateful Alert Rules** with `group_by`, `cooldown_seconds`, and `renotify_seconds` matching your PRTG trigger cadence.
4. Configure maintenance windows as **Silences** on `/settings/notifications` and route schedules as **Schedules**.

### Step 5: Verify parity with SRQL before retiring PRTG

Run these queries in the SRQL explorer (or via `/api/query`) to confirm ServiceRadar collects the same inventory, metrics, traps, and flows as PRTG:

```srql
# 1. Confirm imported and discovered devices match PRTG counts and availability
in:devices stats:count() as total by type
in:devices ip:192.0.2.0/24 sort:hostname:asc limit:50

# 2. Verify SNMP polling metrics are arriving for migrated devices
in:snmp_metrics time:last_1h sort:timestamp:desc limit:25
in:timeseries_metrics metric_type:"snmp" time:last_1h stats:count() as samples by metric_name

# 3. Verify SNMP trap ingestion and MIB normalization
in:logs service_name:"serviceradar-trapd" time:last_24h sort:timestamp:desc limit:25

# 4. Verify NetFlow/sFlow/IPFIX collection (requires StarRocks enabled)
in:flows time:last_1h stats:sum(bytes_total) as bytes by src_endpoint_ip sort:bytes:desc limit:10
```

If SNMP traps are missing, verify devices export UDP 162 to `serviceradar-trapd` and check trapper logs. If `in:flows` returns an error noting StarRocks is required, confirm `STARROCKS_ENABLED=true` (Compose) or `analytics.starrocks.enabled: true` (Helm) and that `flow-collector` is running. Keep PRTG running in read-only or muted-alert mode for at least one full billing or on-call cycle before decommissioning probes.

## Next steps

- [Self-hosted Quickstart](./quickstart.md) -- end-to-end onboarding for Docker Compose and Helm
- [Cloud Quickstart](./cloud-quickstart.md) -- deploy a managed tenant on ServiceRadar Cloud
- [SNMP Ingest Guide](./snmp.md) -- profiles, OID templates, trap processing, and multi-agent polling
- [SRQL Tutorial](./srql-tutorial.md) -- learn query grammar, aggregations, and downsampling
- [Request a demo](https://serviceradar.cloud/request-demo) -- discuss migration planning and commercial support

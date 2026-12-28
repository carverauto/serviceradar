---
title: Migrate from Zabbix to ServiceRadar
description: Technical migration guide for teams moving from Zabbix to ServiceRadar, mapping hosts, templates, items, proxies, triggers, and actions, with honest gaps, deployment commands, credential setup, and SRQL verification queries.
---

# Migrate from Zabbix to ServiceRadar

ServiceRadar is an Apache-2.0 open-source network management, IT observability, and security analytics platform built for distributed edge, campus, data center, and cloud environments. This guide helps teams migrating from Zabbix map hosts, host groups, templates, proxies, triggers, and actions to ServiceRadar's agent, SNMP, OpenTelemetry, SRQL rule engine, and notification pipeline. It calls out what translates directly, where Zabbix's templating and active-item model differs, and how to validate parity before retiring Zabbix.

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

| Capability | Zabbix concept | ServiceRadar equivalent |
| --- | --- | --- |
| Devices & inventory | Hosts, host groups, tags, host inventory | Unified inventory (`in:devices`) with **+ Add Device** CSV import, [Network Sweeps](./network-sweeps.md), [NetBox](./netbox.md)/[Armis](./armis.md)/[Proxmox VE](./proxmox.md)/[Kubernetes](./kubernetes-ingestion.md) sync, hierarchical device groups, and [DIRE identity deduplication](./dire-identity-model.md) |
| Remote collection | Zabbix Proxy (active/passive) and Zabbix Agent / Agent 2 | Distributed Linux agents (`serviceradar-agent`) pushing outbound over mTLS gRPC to `agent-gateway`; host telemetry via [Sysmon Profiles](./sysmon-profiles.md) and [OpenTelemetry](./otel.md) |
| Discovery | Network discovery rules (ICMP/SNMP/TCP) and active agent autoregistration | Scheduled [Network Sweeps](./network-sweeps.md) (ICMP, TCP SYN, TCP connect, MTR), [Mapper discovery](./discovery.md) (SNMP/LLDP/CDP plus MikroTik RouterOS and UniFi APIs), passive mDNS / host DPI via [`netprobe`](./netprobe.md), and automated agent enrollment |
| SNMP polling, traps & MIBs | SNMP templates, SNMP walk items, `snmptrapd` + `zabbix_trap_receiver.pl` | [SNMP Profiles](./snmp.md) with SRQL device targeting, built-in and custom OID templates, CNPG-encrypted credential rules, stateless Rust `serviceradar-trapd` (UDP 162), shipped and operator-uploaded MIB catalogs (`/settings/snmp/mibs`), MIB Browser and live SNMP Walk (`/diagnostics/mibs`) |
| Interfaces & flow telemetry | Network interface LLD templates and calculated rate items | SNMP interface counter polling (auto-upgraded to 64-bit `ifXTable` on v2c/v3) plus native Rust flow collector for NetFlow v5/v9, sFlow, and IPFIX over TLS/TCP backed by StarRocks (`in:flows`, `in:attributed_flows`) -- see [NetFlow](./netflow.md) |
| Alerts & notifications | Triggers, problem events, trigger actions, media types, escalations, maintenance periods | [Rule Builder](./rule-builder.md) (`/settings/rules`) for Zen log normalization, log promotion, and stateful alert rules; [Anomaly Engine](./anomaly-engine.md) for stateful episode detection; [Notifications](./notifications.md) with escalation policies, schedules, silences, auditable Delivery Log, and native Discord, Slack, email, webhook plus declarative HTTP providers (PagerDuty, Opsgenie, Teams, Mattermost, etc.) |
| Users, SSO & RBAC | User groups, user roles (User/Admin/Super Admin), host-group permissions, SAML/LDAP | Local accounts, [OIDC SSO](./auth-configuration.md), [Group Permission Mapping](./group-permission-mapping.md), built-in roles (`viewer`, `helpdesk`, `operator`, `admin`), custom role profiles, and scoped device-group grants -- see [Roles & Permissions](./rbac-and-roles.md) |
| Dashboards & APIs | Dashboards, widget pages, Zabbix maps, JSON-RPC API | Built-in LiveView ops views, [SRQL explorer](./srql-language-reference.md), custom React modules via the [Dashboard SDK](./dashboard-sdk.md), REST/JSON:API endpoints ([API Reference](./api-reference.md)), and optional [MCP server](./mcp-integration.md) |

## What does not map directly -- and practical workarounds

Zabbix is built around a generic item/preprocessing/trigger/LLD engine and a cross-platform endpoint agent. These capabilities do not translate one-to-one into ServiceRadar:

- **Zabbix Agent / Agent 2 active items, `UserParameter`, and Windows/AIX/macOS host plugins**: ServiceRadar focuses on Linux edge agents (`serviceradar-agent`) with [Sysmon Profiles](./sysmon-profiles.md) and does not execute Zabbix `system.run[]` / `UserParameter` shell commands or ship a drop-in replacement for Zabbix Agent 2's built-in MySQL/PostgreSQL/Redis/Windows plugins. **Workaround**: Deploy [OpenTelemetry Collector](./otel.md) on application hosts (including Windows) to ship host, database, and service metrics/logs via OTLP, or package custom checks as sandboxed [Wasm Plugins](./wasm-plugins.md).
- **Low-Level Discovery (LLD) rules and template XML/YAML import**: ServiceRadar cannot import Zabbix template YAML/XML files directly, nor does it expose a general-purpose JSONPath/JavaScript LLD preprocessing pipeline to dynamically synthesize arbitrary items and triggers. **Workaround**: For SNMP interface tables, ServiceRadar walks `IF-MIB` / `ifXTable` columns automatically inside [SNMP Profiles](./snmp.md). For custom OID tables, define custom OID templates in **Settings -> SNMP Profiles** (`/settings/snmp`). For dynamic cloud or inventory discovery, use [Kubernetes Ingestion](./kubernetes-ingestion.md), [Proxmox VE](./proxmox.md), [NetBox](./netbox.md), or [Wasm Plugins](./wasm-plugins.md).
- **Zabbix trigger expressions and hysteresis macros**: Expressions such as `avg(/host/key,5m)>80 and nodata(/host/key,10m)=0` with multi-step calculated items and user macros (`{$THRESHOLD}`) have no direct expression-parser equivalent in ServiceRadar. **Workaround**: Model alert logic with **Stateful Alert Rules** in [Rule Builder](./rule-builder.md) (subject/service/severity matching, time windows, `group_by`, `cooldown_seconds`, `renotify_seconds`) and let the [Anomaly Engine](./anomaly-engine.md) handle rolling robust-z, seasonal drift, and capacity-runway episodes without hand-tuned static macros.
- **Zabbix Web Scenarios and JMX / ODBC database polling**: ServiceRadar does not include an embedded multi-step browser/HTTP scenario recorder, Java JMX gateway, or ODBC poller. **Workaround**: Use [OpenTelemetry](./otel.md) instrumentation for JVM and database metrics, [Wasm Plugins](./wasm-plugins.md) for custom HTTP/API endpoint checks, and declarative checks for service/posture assertions (see [Solution Packs & Declarative Checks](./solution-packs.md)).
- **Zabbix Remote Commands**: ServiceRadar does not trigger arbitrary shell commands over an agent socket on alert firing. **Workaround**: Use reviewed [Ansible](./ansible.md) playbooks (via AWX/AAP) or northbound webhook actions gated by RBAC and audit logging.

## Step-by-step migration workflow

### Step 1: Deploy ServiceRadar

Install ServiceRadar via Docker Compose or Helm, or start a hosted workspace on [ServiceRadar Cloud](https://serviceradar.cloud/solutions/hosted-serviceradar-cloud) ([Cloud Quickstart](./cloud-quickstart.md)).

For Docker Compose with SNMP traps, NetFlow/sFlow/IPFIX, BMP, and StarRocks (required for flow storage):

```bash
git clone https://github.com/carverauto/serviceradar.git
cd serviceradar
export APP_TAG=<published-release-tag>
# Set STARROCKS_ROOT_PASSWORD in .env before starting the starrocks profile
STARROCKS_ENABLED=true docker compose --profile starrocks --profile network-ingest up -d
docker compose logs config-updater | grep "Password:"
```

Sign in at `http://localhost` with `root@localhost` and the password from the `config-updater` logs. If you do not need flow analytics or BMP yet, omit `--profile starrocks` and `STARROCKS_ENABLED=true`.

For Kubernetes (see [Helm Configuration](./helm-configuration.md)):

```bash
helm show chart oci://ghcr.io/carverauto/charts/serviceradar | grep '^version'
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> \
  -n serviceradar --create-namespace \
  -f my-values.yaml
```

For remote sites previously monitored through Zabbix Proxies, install a Linux `serviceradar-agent` in each site using [Edge Agent Onboarding](./edge-agent-onboarding.md). Agents connect outbound over mTLS gRPC and do not require an inbound database or Zabbix Server trapper port.

### Step 2: Configure encrypted credentials, SNMP profiles, and sweep groups

1. Open **Settings -> System -> Security -> Credentials and Rules** (`/settings/networks/credentials`) and store SNMPv2c/v3 credentials encrypted in CNPG (prefer SNMPv3 `authPriv` with SHA-256 and AES-256). Note that Zabbix host-level secret macros (`{$SNMP_COMMUNITY}`) should be replaced by scoped credential rules binding provider `snmp`, purpose `snmp_monitoring`, an agent scope, and an SRQL target query. See [Credential Management](./credentials.md).
2. Open **Settings -> SNMP Profiles** (`/settings/snmp`) to configure polling intervals, timeouts, retries, and OID templates. Upload vendor MIB modules at **Settings -> SNMP MIB Uploads** (`/settings/snmp/mibs`) and validate OID translation in **MIB Browser** (`/diagnostics/mibs`).
3. Open **Settings -> Networks** (`/settings/networks`) and create sweep groups for ICMP ping and TCP service reachability checks previously run by Zabbix simple checks.
4. For Linux hosts where Zabbix Agent collected CPU, memory, disk, and process metrics, configure [Sysmon Profiles](./sysmon-profiles.md) on enrolled ServiceRadar agents (or ship host metrics via [OpenTelemetry](./otel.md)).

### Step 3: Import or discover devices

Export hosts from Zabbix (`host.get` via JSON-RPC or the UI CSV export) and ingest them via:

- **CSV import**: On **Devices**, click **+ Add Device** and select **CSV**. Provide `hostname` or `ip` per row, plus optional `name`, `mac`, `vendor_name`, `model`, `zone`, `partition`, `type`, `device_groups`, `tags`, and `metadata`. Example:

  ```csv
  name,hostname,ip,type,vendor_name,tags,device_groups
  app-srv-01,app-srv-01.example,192.0.2.30,Server,Dell,env=prod;site=dc1,DC1 / App Servers
  core-sw-01,core-sw-01.example,192.0.2.10,Switch,Arista,role=core;site=dc1,DC1 / Network
  wan-rtr-01,wan-rtr-01.example,203.0.113.1,Router,Juniper,role=wan;site=dc2,DC2 / Edge
  ```

- **Network Sweeps**: Target static CIDRs (for example `192.0.2.0/24`) with **Add newly found hosts to inventory** enabled to replace Zabbix network discovery rules.
- **SNMP Mapper discovery**: Create jobs in **Settings -> Networks -> Discovery** (`/settings/networks/discovery`) to discover interfaces and LLDP/CDP topology links.
- **External inventory sync**: Connect [NetBox](./netbox.md), [Armis](./armis.md), [Proxmox VE](./proxmox.md), or [Kubernetes Ingestion](./kubernetes-ingestion.md) directly. [DIRE](./dire-identity-model.md) deduplicates hosts across discovery sources.

### Step 4: Recreate alerts and notification channels

1. Open **Settings -> Notifications** (`/settings/notifications`) and recreate Zabbix media types as **Channels** (native `slack`, `discord`, `webhook`, `email`, or declarative providers such as `pagerduty`, `opsgenie`, `teams`, and `mattermost`). For self-hosted email, configure SMTP under **Settings -> Mail** first.
2. Build an **Escalation Policy** (mapping Zabbix action step delays and `if_unacknowledged` rules) and bind it to an enabled **Route**. Alerts that match no route record `no_matching_route` in the **Delivery Log**.
3. Open **Settings -> Rules** (`/settings/rules`) to review Zen normalization rules (such as `snmp_severity` for `logs.snmp`), add **Log Promotion Rules**, and create **Stateful Alert Rules** with `group_by`, `cooldown_seconds`, and `renotify_seconds`.
4. Recreate Zabbix maintenance periods as **Silences** on `/settings/notifications`.

### Step 5: Verify parity with SRQL before retiring Zabbix

Use SRQL to verify that migrated hosts, SNMP counters, host/generic metrics, traps, and flows match Zabbix collection:

```srql
# 1. Confirm host inventory counts and availability match Zabbix host groups
in:devices stats:count() as total by type
in:devices ip:192.0.2.0/24 sort:hostname:asc limit:50

# 2. Verify SNMP polling metrics
in:snmp_metrics time:last_1h sort:timestamp:desc limit:25

# 3. Verify generic time-series and sysmon host metrics
in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_1h stats:avg(value) as avg_cpu by device_id

# 4. Verify SNMP trap ingestion (UDP 162 -> serviceradar-trapd -> logs.snmp)
in:logs service_name:"snmp" time:last_24h sort:timestamp:desc limit:25

# 5. Verify NetFlow/sFlow/IPFIX collection (requires StarRocks enabled)
in:flows time:last_1h stats:sum(bytes_total) as bytes by src_endpoint_ip sort:bytes:desc limit:10
```

Run both platforms in parallel through at least one full on-call rotation and compare alert volume in the **Delivery Log** (`/settings/notifications`) before disabling Zabbix actions and decommissioning proxies.

## Next steps

- [Self-hosted Quickstart](./quickstart.md) -- end-to-end onboarding for Docker Compose and Helm
- [Cloud Quickstart](./cloud-quickstart.md) -- deploy a managed tenant on ServiceRadar Cloud
- [SNMP Ingest Guide](./snmp.md) -- profiles, OID templates, trap processing, and multi-agent polling
- [SRQL Tutorial](./srql-tutorial.md) -- learn query grammar, aggregations, and downsampling
- [Request a demo](https://serviceradar.cloud/request-demo) -- discuss migration planning and commercial support

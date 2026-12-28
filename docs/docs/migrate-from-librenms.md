---
title: Migrate from LibreNMS to ServiceRadar
description: Technical migration guide for teams moving from LibreNMS to ServiceRadar, covering concept mapping, honest gaps such as Oxidized and PHP alert templates, deployment commands, device import, SNMP/MIB parity, and SRQL verification.
---

# Migrate from LibreNMS to ServiceRadar

ServiceRadar is an Apache-2.0 open-source network management, IT observability, and security analytics platform designed to run distributed across cloud, data center, and edge networks. This guide helps teams migrating from LibreNMS translate pollers, RRD/Influx metrics, discovery modules, alert rules, and transport templates onto ServiceRadar's agent-based architecture, CNPG/TimescaleDB + StarRocks storage, and SRQL query engine. It documents both direct equivalents and the LibreNMS workflows that require companion tools or refactoring.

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

| Capability | LibreNMS concept | ServiceRadar equivalent |
| --- | --- | --- |
| Devices & inventory | MySQL device table, device groups, `lnms device:add`, NetBox/API scripts | Unified inventory (`in:devices`) with **+ Add Device** CSV import, [Network Sweeps](./network-sweeps.md), [NetBox](./netbox.md)/[Armis](./armis.md)/[Proxmox VE](./proxmox.md)/[Kubernetes](./kubernetes-ingestion.md) sync, hierarchical device groups, and [DIRE identity deduplication](./dire-identity-model.md) |
| Discovery & polling | Poller groups, `poller-wrapper.py`, discovery modules (xDP, ARP, BGP, OS) | Distributed Linux agents (`serviceradar-agent`) pushing outbound over mTLS gRPC; scheduled [Network Sweeps](./network-sweeps.md) and [Mapper discovery](./discovery.md) (SNMP/LLDP/CDP plus MikroTik RouterOS and UniFi APIs); passive mDNS / host DPI via [`netprobe`](./netprobe.md) |
| SNMP polling, traps & MIBs | Per-OS PHP/YAML discovery definitions, `snmptrapd` integration, bundled MIB tree | [SNMP Profiles](./snmp.md) with SRQL targeting, built-in and custom OID templates, CNPG-encrypted credential rules, stateless Rust `serviceradar-trapd` (UDP 162), shipped and uploaded MIB catalogs (`/settings/snmp/mibs`), MIB Browser and live SNMP Walk (`/diagnostics/mibs`) |
| Interfaces & flow telemetry | RRDtool / InfluxDB interface graphs, `ports` table, optional NfSen companion | SNMP interface counter polling (auto-upgraded to 64-bit `ifXTable` on v2c/v3) plus native Rust flow collector for NetFlow v5/v9, sFlow, and IPFIX over TLS/TCP stored in StarRocks (`in:flows`, `in:attributed_flows`) and [BGP/BMP routing visibility](./bgp-routing.md) |
| Alerts & notifications | SQL-backed alert rule builder, PHP/Blade alert templates, alert transports | [Rule Builder](./rule-builder.md) (`/settings/rules`) for Zen log normalization, log promotion, and stateful alert rules; [Anomaly Engine](./anomaly-engine.md) for stateful episode detection; [Notifications](./notifications.md) with escalation policies, schedules, silences, Delivery Log, and Discord, Slack, email, webhook, plus declarative HTTP providers (PagerDuty, Opsgenie, Mattermost, Teams, Rocket.Chat, Telegram, ntfy, Gotify) |
| Users, SSO & RBAC | Local auth, LDAP/AD/SAML/SSO, normal/global-read/admin levels, device-group permissions | Local accounts, [OIDC SSO](./auth-configuration.md), [Group Permission Mapping](./group-permission-mapping.md), built-in roles (`viewer`, `helpdesk`, `operator`, `admin`), custom role profiles, and scoped device-group grants -- see [Roles & Permissions](./rbac-and-roles.md) |
| Dashboards & APIs | Built-in widget dashboards, Weathermap plugin, `/api/v0` REST API | Built-in LiveView ops views, [SRQL explorer](./srql-language-reference.md), custom React modules via the [Dashboard SDK](./dashboard-sdk.md), REST/JSON:API endpoints ([API Reference](./api-reference.md)), and optional [MCP server](./mcp-integration.md) |

## What does not map directly -- and practical workarounds

LibreNMS excels at automatic per-OS SNMP schema definitions and integrates tightly with classic ISP/campus companion tools. Account for these differences during migration:

- **Oxidized / RANCID configuration backup integration**: ServiceRadar does not include a built-in network device config backup, diff, or versioning UI comparable to LibreNMS's Oxidized integration. **Workaround**: Keep Oxidized (or an equivalent Git-backed config archival tool) running alongside ServiceRadar. You can feed inventory into Oxidized from ServiceRadar's REST API or NetBox while using ServiceRadar for telemetry, topology, and alerting.
- **Custom PHP/Blade alert templates and SQL macros**: LibreNMS lets operators author arbitrary PHP/Blade templates and raw MySQL alert queries. ServiceRadar intentionally replaces raw SQL/template execution with declarative Zen normalization, promotion rules, stateful alert rules, and templated notification providers. **Workaround**: Translate alert conditions into [Rule Builder](./rule-builder.md) rules and format outbound HTTP payloads with [Declarative Notification Providers](./notification-providers.md) or [Wasm Notification Plugins](./notification-plugin-authoring.md).
- **Large built-in per-OS vendor YAML library (hundreds of obscure chassis/UPS/sensor definitions)**: ServiceRadar ships standard MIB-II/IF-MIB templates plus common vendor templates (Cisco, Juniper, Arista) and supports operator-uploaded MIBs, but does not automatically discover every vendor-specific optical DOM, PDU bank, or environmental sensor table out of the box the way LibreNMS's `includes/definitions/` tree does. **Workaround**: Upload vendor MIBs at `/settings/snmp/mibs`, verify OIDs with **Live SNMP Walk** (`/diagnostics/mibs`), and create reusable custom OID templates under **Settings -> SNMP Profiles** (`/settings/snmp`).
- **RRDtool file archive import**: ServiceRadar stores metrics in CNPG/TimescaleDB (or StarRocks when enabled) and does not import historical `.rrd` files. **Workaround**: Retain LibreNMS in read-only mode during your lookback window (for example 30-90 days) while ServiceRadar accumulates fresh telemetry, and export static summaries if long-term compliance archives are required.
- **Built-in Nagios check (`services`) runner & Smokeping integration**: ServiceRadar does not bundle Nagios-style shell plugin scripts or Smokeping RRD graphs. **Workaround**: Use active [Network Sweeps](./network-sweeps.md) including scheduled `mtr` mode for path loss/latency tracking, [Sysmon Profiles](./sysmon-profiles.md) for host telemetry, and [Wasm Plugins](./wasm-plugins.md) for sandboxed custom service checks.

## Step-by-step migration workflow

### Step 1: Deploy ServiceRadar

Stand up ServiceRadar via Docker Compose or Helm, or use a managed tenant on [ServiceRadar Cloud](https://serviceradar.cloud/solutions/hosted-serviceradar-cloud) ([Cloud Quickstart](./cloud-quickstart.md)).

For Docker Compose with SNMP traps, NetFlow/sFlow/IPFIX, BMP, and StarRocks enabled:

```bash
git clone https://github.com/carverauto/serviceradar.git
cd serviceradar
export APP_TAG=<published-release-tag>
# Set STARROCKS_ROOT_PASSWORD in .env before starting the starrocks profile
STARROCKS_ENABLED=true docker compose --profile starrocks --profile network-ingest up -d
docker compose logs config-updater | grep "Password:"
```

Sign in at `http://localhost` as `root@localhost` using the generated password from `config-updater`. If you do not plan to ingest NetFlow/sFlow/IPFIX or BMP yet, omit `--profile starrocks` and `STARROCKS_ENABLED=true`.

For Kubernetes (see [Helm Configuration](./helm-configuration.md)):

```bash
helm show chart oci://ghcr.io/carverauto/charts/serviceradar | grep '^version'
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> \
  -n serviceradar --create-namespace \
  -f my-values.yaml
```

If you run LibreNMS distributed pollers across multiple sites or VRFs, deploy a `serviceradar-agent` in each reachable segment via [Edge Agent Onboarding](./edge-agent-onboarding.md). Unlike LibreNMS distributed pollers, agents do not connect directly to MySQL/Redis/RRDcached; they communicate outbound to `agent-gateway` over mTLS gRPC.

### Step 2: Configure encrypted credentials and SNMP profiles

1. Open **Settings -> System -> Security -> Credentials and Rules** (`/settings/networks/credentials`) and store your SNMPv2c communities or SNMPv3 credentials (prefer `authPriv` with SHA-256 and AES-256) encrypted in CNPG.
2. Create credential rules binding provider `snmp`, purpose `snmp_monitoring`, an agent scope, and an SRQL target query (for example `in:devices tags.role:network`). See [Credential Management](./credentials.md).
3. Open **Settings -> SNMP Profiles** (`/settings/snmp`) to define polling intervals, timeouts, retries, and attach OID templates. Upload any vendor MIBs you previously kept under LibreNMS's `mibs/` directory at **Settings -> SNMP MIB Uploads** (`/settings/snmp/mibs`), then validate OIDs in **MIB Browser** (`/diagnostics/mibs`).
4. Open **Settings -> Networks** (`/settings/networks`) and create sweep groups for ICMP reachability and TCP port checks.

### Step 3: Import or discover devices

Export your LibreNMS device inventory via `/api/v0/devices` (or `SELECT hostname, ip, sysName, hardware, os, type FROM devices`) and import it using any combination of:

- **CSV import**: On **Devices**, open **+ Add Device** and select **CSV**. Each row needs `hostname` or `ip` and accepts `name`, `mac`, `vendor_name`, `model`, `zone`, `partition`, `type`, `device_groups`, `tags`, and `metadata`. Example:

  ```csv
  name,hostname,ip,type,vendor_name,model,tags,device_groups
  agg-sw-01,agg-sw-01.example,192.0.2.11,Switch,Arista,DCS-7050SX3,role=agg;site=dc1,DC1 / Aggregation
  pe-rtr-01,pe-rtr-01.example,198.51.100.12,Router,Juniper,MX204,role=edge;site=dc1,DC1 / Edge
  spine-01,spine-01.example,203.0.113.5,Switch,Cisco,Nexus-9300,role=spine;site=dc2,DC2 / Fabric
  ```

- **SNMP Mapper discovery**: Create a scheduled job in **Settings -> Networks -> Discovery** (`/settings/networks/discovery`) with manual seeds or an `in:devices` SRQL query. Enable LLDP/CDP recursion to rebuild L2/L3 topology links in Dgraph ([Network Topology](./network-topology.md)).
- **Network Sweeps**: Define CIDR blocks such as `192.0.2.0/24` with **Add newly found hosts to inventory** enabled.
- **NetBox / Proxmox / Armis sync**: If LibreNMS was fed from NetBox or a hypervisor API, configure ServiceRadar's native sync integrations directly ([NetBox](./netbox.md), [Proxmox VE](./proxmox.md), [Armis](./armis.md)). [DIRE](./dire-identity-model.md) reconciles overlapping sources into canonical device records.

### Step 4: Recreate alerts and notification transports

1. Open **Settings -> Notifications** (`/settings/notifications`) and recreate your LibreNMS alert transports as **Channels** (native `slack`, `discord`, `webhook`, `email`, or declarative providers such as `pagerduty`, `opsgenie`, `mattermost`, `teams`, `telegram`, `ntfy`, and `gotify`). Configure SMTP under **Settings -> Mail** for self-hosted email alerts.
2. Add an escalation policy and an enabled route under **Routes and Escalation** so fired alerts are delivered rather than recorded as `no_matching_route` in the **Delivery Log**.
3. Open **Settings -> Rules** (`/settings/rules`) to inspect Zen rules for `logs.snmp` (`snmp_severity`) and `logs.syslog`, create **Log Promotion Rules** for trap/syslog alerts, and recreate LibreNMS port/device/threshold rules as **Stateful Alert Rules**.
4. Configure maintenance windows as **Silences** on `/settings/notifications`.

### Step 5: Verify parity with SRQL before retiring LibreNMS

Confirm that device counts, SNMP polling, traps, and flow telemetry match LibreNMS expectations using SRQL:

```srql
# 1. Compare device counts and types against LibreNMS inventory
in:devices stats:count() as total by type
in:devices ip:192.0.2.0/24 sort:hostname:asc limit:50

# 2. Verify SNMP metrics and interface counters are populating
in:snmp_metrics time:last_1h sort:timestamp:desc limit:25
in:timeseries_metrics metric_type:"snmp" time:last_1h stats:count() as samples by metric_name

# 3. Verify SNMP trap ingestion (UDP 162 -> serviceradar-trapd -> logs.snmp)
in:logs service_name:"snmp" time:last_24h sort:timestamp:desc limit:25

# 4. Verify NetFlow/sFlow/IPFIX collection (requires StarRocks enabled)
in:flows time:last_1h stats:sum(bytes_total) as bytes by src_endpoint_ip sort:bytes:desc limit:10
```

Also verify `in:interfaces latest:true` for expected switch/router interface counts and `in:bmp_peer_sessions` if you migrated BGP peering visibility. Once alerts trigger accurately across at least one full maintenance and on-call cycle, disable LibreNMS polling and keep the old UI read-only until your RRD lookback period expires.

## Next steps

- [Self-hosted Quickstart](./quickstart.md) -- end-to-end onboarding for Docker Compose and Helm
- [Cloud Quickstart](./cloud-quickstart.md) -- deploy a managed tenant on ServiceRadar Cloud
- [SNMP Ingest Guide](./snmp.md) -- profiles, OID templates, trap processing, and multi-agent polling
- [SRQL Tutorial](./srql-tutorial.md) -- learn query grammar, aggregations, and downsampling
- [Request a demo](https://serviceradar.cloud/request-demo) -- discuss migration planning and commercial support

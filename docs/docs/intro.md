---
sidebar_position: 1
title: ServiceRadar Introduction
description: Overview of ServiceRadar's self-hosted and cloud platform for network management, SNMP, observability, security analytics, passive DPI, and camera VMS/NVR.
---

# ServiceRadar Introduction

ServiceRadar is an open-source (Apache-2.0) network management, IT observability, security analytics, and camera VMS/NVR platform built in Elixir, Rust, and Go. It is designed for infrastructure and distributed edge teams that want device discovery, telemetry ingestion, topology mapping, alerting, and durable edge collection in one self-hosted or hosted stack.

## What ServiceRadar Covers

- **Network management:** Discover, map, and monitor infrastructure with SNMPv1/v2c/v3 polling, MIB-translated traps, a built-in MIB Browser and live SNMP Walk, network sweeps, NetFlow/sFlow/IPFIX, BGP/BMP, and ServiceRadar Atlas topology maps backed by Dgraph.
- **IT operations and edge collection:** Monitor hosts and services with distributed agents that spool metrics, results, and inventory to disk as signed [Durable Edge Records](./durable-edge-records.md) so restarts and outages do not silently drop data.
- **Observability and analytics:** Ingest OpenTelemetry (traces, logs, metrics), syslog, and SNMP telemetry through NATS JetStream. Detect drift and spikes with the [Anomaly Engine](./anomaly-engine.md), query everything with SRQL, and optionally connect [MCP](./mcp-integration.md) clients for read-only investigation.
- **Security and passive visibility:** Normalize syslog, runtime security events ([Falco](./falco.md)), and vulnerability assessments into one alertable store, and deploy the [netprobe](./netprobe.md) eBPF/AF_XDP add-on for process-to-flow attribution and passive IT/IoT/OT DPI.
- **Camera VMS/NVR and extensibility:** Onboard IP cameras with open-source continuous NVR recording, S3 archiving, live WebRTC playback, and legal holds ([Camera Recording & NVR](./camera-recording.md)), add optional on-premises AI indexing with [ServiceRadar Vantage](./vantage.md), run RF surveys with [FieldSurvey Sidekick](./fieldsurvey-sidekick.md), and extend the platform with [Wasm Plugins](./wasm-plugins.md), the [Dashboard SDK](./dashboard-sdk.md), and [Solution Packs](./solution-packs.md).

## Key Components

1. **Agent (Go):** Runs on monitored hosts or edge sites, collects checks and embedded SNMP polls, runs sandboxed Wasm plugins, and spools signed edge records to disk.
2. **Agent-Gateway (Elixir):** Edge ingress for agents; validates grants and signatures and acknowledges records only after NATS JetStream stores them.
3. **Core (`core-elx`, Elixir/Phoenix/Ash):** Control plane for orchestration, Oban scheduling, alerting, and writer coordination, paired by default with the Rust `telemetry-writer` service for telemetry ingestion.
4. **Web UI (`web-ng`, Phoenix LiveView):** Real-time console, ServiceRadar Atlas, camera playback, SRQL explorer (embedded Rust NIF), REST APIs, and optional `/mcp` endpoint.
5. **NATS JetStream:** Durable messaging backbone for edge-record and bulk telemetry streams so real-time consumers see data as it arrives.
6. **Collectors (Rust/Go):** Dedicated ingestion for syslog/OTLP (`log-collector`), SNMP traps (`trapd`), NetFlow/sFlow/IPFIX (`flow-collector`), and BGP/BMP (`arancini`).
7. **Storage:**
   - **CloudNativePG (PostgreSQL + TimescaleDB + pgvector):** Inventory, configuration, current state, and the default telemetry store when StarRocks is off.
   - **StarRocks (optional):** Analytical warehouse (shared-nothing or S3-backed shared-data) for high-volume telemetry, logs, traces, metrics, and long-term retention. NetFlow/sFlow/IPFIX and attributed flows require StarRocks.
   - **Dgraph:** Topology graph backing ServiceRadar Atlas.

See [Architecture](./architecture.md) and [Data Pipeline](./data-pipeline.md) for the full design.

## Security Model

- **Automated service and agent identity:** Cloud, Helm, and Docker Compose installs provision platform TLS and agent enrollment credentials automatically. Day-1 onboarding uses UI onboarding packages rather than manual CA setup.
- **Authentication and sessions:** Local passwords, optional [local passkeys](./auth-configuration.md#local-passkeys), Direct SSO (OIDC), or gateway-proxied JWT auth with expirable UI and API sessions.
- **Role-based access control:** Instance-scoped roles and permissions covering settings, devices, telemetry, cameras, and APIs.
- **Unified encrypted credentials:** Device and integration secrets (SNMP communities/v3, API tokens, camera credentials) live encrypted in CNPG and are bound through scoped rules.

See [Authentication](./auth-configuration.md), [Group Permission Mapping](./group-permission-mapping.md), [Roles & Permissions](./rbac-and-roles.md), and [Credentials](./credentials.md). Custom-CA setups remain documented in [TLS & mTLS](./tls-security.md).

## Recommended Reading Order

### Deploy
1. **[Cloud Quickstart](./cloud-quickstart.md)** - Hosted SaaS runbook (agents, SSO, collectors, RBAC)
2. **[Self-Hosted Quickstart](./quickstart.md)** - Copy-paste Docker Compose or Helm install to first data
3. **[Docker Setup](./docker-setup.md)** - Compose runtime details, upgrades, profiles, and TLS
4. **[Kubernetes (Helm)](./helm-configuration.md)** - Production cluster configuration
5. **[Authentication](./auth-configuration.md)** - Users, sessions, and SSO
6. **[Outbound Mail](./outbound-mail.md)** - SMTP for alert email, reports, and resets

### Get Data In
7. **[Device Configuration](./device-configuration.md)** - Prepare devices for SNMP, syslog, and traps
8. **[SNMP Ingest Guide](./snmp.md)** - Embedded SNMP polling, traps, and MIB management
9. **[Data Pipeline](./data-pipeline.md)** - JetStream consumers and storage routing

### Query and Alert
10. **[SRQL Tutorial](./srql-tutorial.md)** - Learn the `key:value` query language
11. **[Rule Builder](./rule-builder.md)** - Turn SRQL queries into alerts
12. **[Notifications Quickstart](./notification-quickstart.md)** - Route alerts to Slack, Discord, email, or webhooks

### Go Deeper
13. **[Architecture](./architecture.md)** - Full system architecture
14. **[Edge Model](./edge-model.md)** - Agent lifecycle, config delivery, and command bus
15. **[Wasm Plugins](./wasm-plugins.md)** - Sandboxed plugin system and SDKs

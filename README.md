<div align="center">

[![Website](https://img.shields.io/website?up_message=SERVICERADAR&down_message=DOWN&url=https%3A%2F%2Fserviceradar.cloud&style=for-the-badge)](https://serviceradar.cloud)
[![Developer Portal](https://img.shields.io/badge/developer%20portal-SDKs%20%26%20guides-4f46e5?style=for-the-badge)](https://developer.serviceradar.cloud)
[![Apache 2.0 License](https://img.shields.io/badge/license-Apache%202.0-blueviolet?style=for-the-badge)](./LICENSE)

</div>

# ServiceRadar

ServiceRadar is a self-hosted, Apache-2.0 open-source network management, IT observability, security analytics, and camera VMS/NVR platform built in Elixir, Rust, and Go. It is designed for infrastructure and distributed edge teams that need SNMP monitoring, packet-level visibility, telemetry ingestion, topology mapping, and durable edge collection in one stack without per-sensor or per-camera licensing fees.

[![CNCF Landscape](https://img.shields.io/badge/CNCF%20Landscape-5699C6)](https://landscape.cncf.io/?item=observability-and-analysis--observability--serviceradar)
[![FOSSA Status](https://app.fossa.com/api/projects/custom%2B57999%2Fgit%40github.com%3Acarverauto%2Fserviceradar.git.svg?type=shield&issueType=security)](https://app.fossa.com/projects/custom%2B57999%2Fgit%40github.com%3Acarverauto%2Fserviceradar.git?ref=badge_shield&issueType=security)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/11310/badge)](https://www.bestpractices.dev/projects/11310)
<a href="https://cla-assistant.io/carverauto/serviceradar"><img src="https://cla-assistant.io/readme/badge/carverauto/serviceradar" alt="CLA assistant" /></a>

[Documentation](https://docs.serviceradar.cloud) |
[Self-Hosted Quickstart](https://docs.serviceradar.cloud/docs/quickstart) |
[Cloud Quickstart](https://docs.serviceradar.cloud/docs/cloud-quickstart) |
[Developer Portal](https://developer.serviceradar.cloud) |
[Hosted Cloud](https://serviceradar.cloud/solutions/hosted-serviceradar-cloud) |
[Request a Demo](https://serviceradar.cloud/request-demo)

## Quick Install

### Evaluate on a Synology NAS

For a fresh ServiceRadar install on an x86_64 NAS running DSM 7.2.1 or
later, choose an SPK with the **Web Station** portal. You can install and
use it in your browser. Install **Container Manager** and **Web Station**
(we recommend 4.x) in Package Center. Use a NAS name covered by a trusted
DSM certificate and restrict TCP `18443` to trusted clients on your network.

1. [Download and verify the SPK](./build/packaging/synology/README.md#verify-a-download)
   from a stable [GitHub release](https://github.com/carverauto/serviceradar/releases).
2. In DSM, select **Package Center > Manual Install** and choose the SPK.
   Check that its description lists HTTPS port `18443`. Set the password
   for `root@localhost` in the wizard.
3. Start **ServiceRadar**, click **Open** and sign in with that password.

The SPK includes an agent. Skip the Compose steps below. See the
[Synology quickstart](./docs/docs/quickstart.md#synology-nas-evaluation)
for hardware requirements and older releases. The v1.16.9 SPK has
[private access](./build/packaging/synology/README.md#private-packages)
only. The v1.16.8 release has no SPK.

### Docker Compose (Single Node)

For a command-line installation on Unraid, Synology DSM or a Linux VM on
Proxmox VE, see the
[self-hosted Compose release guide](./docker/compose/self-hosted.md).

Start the full stack locally with automatic mTLS certificate generation, NATS JetStream, CloudNativePG (TimescaleDB + pgvector), Dgraph, `core-elx`, `web-ng`, `agent-gateway`, a local `agent`, and Caddy:

```bash
git clone https://github.com/carverauto/serviceradar.git
cd serviceradar

docker compose pull
docker compose up nats-creds-init
docker compose up -d

# Wait for services to report healthy, then read the generated admin password
docker compose ps
docker compose logs config-updater | grep "Password:"
```

Open `http://localhost` (or `https://localhost` with the generated self-signed cert) and sign in as `root@localhost` with the password printed above.

Notes:
- To allow remote agents to reach this host, set `SERVICERADAR_HOST=<host-ip-or-fqdn>` and `GATEWAY_PUBLIC_BIND=0.0.0.0` in `.env` before running `docker compose up -d`.
- Set `APP_TAG` in `.env` to pin a release image tag (example: `APP_TAG=v1.15.1`).
- On Apple Silicon Macs running `linux/amd64` images under Rosetta 2, set `ELIXIR_ERL_OPTIONS="+fnu +JMsingle true"` in `.env`; see [Docker Setup: Apple Silicon with Rosetta 2](./docs/docs/docker-setup.md#apple-silicon-with-rosetta-2).
- Set `COMPOSE_FILE=docker-compose.yml:docker-compose.dev.yml` in `.env` to enable the dev overlay without passing `-f`.

### Kubernetes (Helm OCI)

The official Helm chart is published to GHCR at `oci://ghcr.io/carverauto/charts/serviceradar`. No repository checkout is needed:

```bash
# Check the latest chart version, then install (create an empty my-values.yaml or pass only overrides)
helm show chart oci://ghcr.io/carverauto/charts/serviceradar | grep '^version'
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> -n serviceradar --create-namespace -f my-values.yaml

# Retrieve the generated password for root@localhost
kubectl get secret serviceradar-secrets -n serviceradar \
  -o jsonpath='{.data.admin-password}' | base64 -d
```

For full first-data verification steps, see the [Self-Hosted Quickstart](https://docs.serviceradar.cloud/docs/quickstart). For managed SaaS, see the [Cloud Quickstart](https://docs.serviceradar.cloud/docs/cloud-quickstart).

## Screenshots

<img width="1470" height="834" alt="Screenshot 2026-09-22 at 3 48 47 AM" src="https://github.com/user-attachments/assets/46259e7a-afe2-4091-b817-2d2e3efc71bb" />
<img width="1470" height="836" alt="Screenshot 2026-09-26 at 9 28 26 PM" src="https://github.com/user-attachments/assets/bd7f0605-3b2a-474d-b0e2-4214d55bab91" />
<img width="1468" height="834" alt="Screenshot 2026-10-20 at 9 58 21 PM" src="https://github.com/user-attachments/assets/89766a6c-bf57-4f53-9eca-1fc1a35aaeff" />

## Capabilities

- **Network Configuration Management (NCM)**. Open `/ncm` to search backups across devices, review compliance results, and monitor script rollouts. Use `/devices/:uid/configs` to capture a configuration and compare revisions. See the [NCM Chasm add-on](./addons/ncm-chasm/README.md) for setup, access requirements, and restore limits.
- **Durable Edge Data Pipeline**: Agents spool metrics, check results, and inventory to disk as signed edge records. The gateway acknowledges a record only after NATS JetStream stores it, and the Rust `telemetry-writer` service (enabled by default alongside `core-elx`) projects telemetry into CNPG or StarRocks. See [Durable Edge Records](./docs/docs/durable-edge-records.md).
- **SNMP Engine**: Embedded agent SNMPv1/v2c/v3 polling, high-rate MIB-translated trap ingestion via `serviceradar-trapd`, an interactive MIB Browser with custom MIB uploads, and live SNMP Walk diagnostics backed by the REST API. See [SNMP Ingest Guide](./docs/docs/snmp.md).
- **Network Discovery and Passive DPI (`netprobe`)**: Automated ICMP/TCP/SNMP/LLDP/CDP sweeps and banner grabbing, plus the privileged Rust `serviceradar-netprobe` add-on using eBPF kprobes, TC taps, and AF_XDP for process-to-flow attribution and passive IT/IoT/OT DPI and fingerprinting. See [Host Network Visibility](./docs/docs/netprobe.md).
- **ServiceRadar Atlas**: GPU-accelerated topology map backed by [Dgraph](https://dgraph.io/). World tiles render with [deck.gl](https://deck.gl/) and [Apache Arrow](https://arrow.apache.org/), bounded scenes run through a WASM logic layer, and a server-side [roaring bitmap](https://github.com/RoaringBitmap/roaring) index filters inventory attributes. See [Network Topology](./docs/docs/network-topology.md).
- **Flows, Routing, and Optional StarRocks Warehouse**: Native NetFlow, sFlow, and IPFIX ingestion (`flow-collector`), BGP/BMP monitoring (`arancini`), OpenTelemetry (gRPC/HTTP), syslog (RFC 3164/5424/ClearPass), and SNMP traps. The log and trap collectors publish OTLP protobuf batches to NATS JetStream, which carries all telemetry before storage. Enable [StarRocks](https://www.starrocks.io/) (shared-nothing or S3 shared-data) for high-volume retention and flow analytics; NetFlow and attributed flows require StarRocks, while other telemetry defaults to CloudNativePG (TimescaleDB).
- **Anomaly and Causal Engines**: Edge and core anomaly detection (robust median/MAD z-scores, CUSUM drift, seasonal hour-of-week baselines, capacity runway forecasting) producing episode-bounded findings, plus real-time root-cause triage and blast-radius isolation using [DeepCausality](https://github.com/deepcausality-rs) (Rust) and roaring bitmaps. See [Anomaly Engine](./docs/docs/anomaly-engine.md).
- **Camera VMS/NVR and FieldSurvey**: Open-source edge IP camera onboarding, continuous local recording via `serviceradar-nvr`, S3-compatible archiving, live WebRTC/WebSocket playback, timeline scrubbing, and legal holds. Optional commercial Vantage add-on provides private on-premises visual indexing and search. Pair with the iOS FieldSurvey app and Raspberry Pi [FieldSurvey Sidekick](./docs/docs/fieldsurvey-sidekick.md) daemon for Wi-Fi and SDR RF surveys. See [Camera Recording & NVR](./docs/docs/camera-recording.md) and [ServiceRadar Vantage](./docs/docs/vantage.md).
- **WASM Plugins and Custom React Dashboard SDK**: Run custom checks in a sandboxed [wazero](https://github.com/wazero/wazero) WebAssembly runtime (Go/Rust SDKs) with proxied, allowlisted networking. Build embedded React dashboards with Arrow-backed SRQL data frames using the [Dashboard SDK](https://developer.serviceradar.cloud/docs/v2/dashboard-sdk).
- **SRQL and MCP**: Query devices, metrics, logs, traces, events, and flows with SRQL (`key:value` syntax), and optionally expose read-only tools and docs search over the Model Context Protocol at `/mcp`. See [SRQL Tutorial](./docs/docs/srql-tutorial.md) and [MCP Integration](./docs/docs/mcp-integration.md).
- **Notifications, Automation, and Security**: Alert routing, escalation policies, delivery logs (Slack, Discord, email, webhooks, Wasm providers), AWX/AAP Ansible playbook execution with OCSF telemetry, mTLS between services, RBAC, OIDC SSO, encrypted credentials in CNPG, Cosign-signed images, and SBOMs. See [Ansible Integration](./docs/docs/ansible.md) and [Credentials](./docs/docs/credentials.md).

## Architecture

1. **Agent (Go)**: Runs on monitored hosts or edge sites; executes checks, embedded SNMP polling, and WASM plugins; spools signed edge records to disk.
2. **Agent-Gateway (Elixir)**: Edge ingress for agents; verifies grants and signatures, publishes accepted records to NATS JetStream, and acknowledges only after JetStream persists them.
3. **Core (`core-elx`, Elixir/Phoenix/Ash)**: Control plane for orchestration, Oban job scheduling, alerting, and EventWriter projection (optionally paired with Rust `telemetry-writer` for high-throughput ingest).
4. **Web UI (`web-ng`, Phoenix LiveView)**: Operator console, ServiceRadar Atlas, camera playback, SRQL explorer, REST APIs, and optional `/mcp` endpoint.
5. **NATS JetStream**: Message backbone for durable edge-record streams and bulk telemetry ingestion so real-time consumers (anomaly detection, causal triage) inspect events as they arrive.
6. **Collectors (Rust/Go)**: Bulk ingestion for syslog/OTLP (`log-collector`), SNMP traps (`trapd`), NetFlow/sFlow/IPFIX (`flow-collector`), and BGP/BMP (`arancini`).
7. **Storage**: CloudNativePG (PostgreSQL with TimescaleDB and pgvector) for inventory, config, current state, and default telemetry; Dgraph for topology; optional StarRocks warehouse for high-volume telemetry and flows.

### Durable Data Pipeline

```text
agent producers -> on-disk spool -> agent-gateway (verify grant + signature)
  -> JetStream TELEMETRY_EDGE_RECORD_V1_BULK (replicated, PubAck)
  -> EventWriter projector + event ledger -> CloudNativePG or StarRocks
                 |
                 +-> dead-letter stream after repeated failures -> replay
```

The agent reclaims a spooled record only after the gateway reports it stored or permanently rejected (rejected records move to local quarantine). The EventWriter ledger turns redeliveries into no-ops; records without a committed ledger row are re-projected on redelivery (OTel log and OCSF republishes can occur twice in that case). Details and troubleshooting: [Durable Edge Records](https://docs.serviceradar.cloud/docs/durable-edge-records).

## WASM-Based Extensibility

ServiceRadar replaces script-and-shell plugins with a sandboxed [WebAssembly runtime](https://github.com/wazero/wazero):

| Feature | ServiceRadar (WASM) | Traditional NMS (Nagios/Zabbix) | Enterprise (SolarWinds) |
| :--- | :--- | :--- | :--- |
| **Isolation** | **Hardware Sandbox** | None (OS Process) | None (User Session) |
| **Dependencies** | **Zero** (Static Binaries) | High (Local Libs/Python) | High (.NET/Runtimes) |
| **Security** | Capability-based (Proxy) | Sudo/Root access | Local Admin / WMI |
| **Portability** | Cross-platform WASM | Script-specific | Windows-centric |
| **Auditability** | Every network call logged | Invisible to Agent | Opaque |

Plugins are filesystem-less by default and reach external targets only through the agent's allowlisted network proxy.

- **Go SDK**: https://github.com/carverauto/serviceradar-sdk-go
- **Rust SDK**: https://github.com/carverauto/serviceradar-sdk-rust

## Dashboard SDK

Author custom React dashboards that run inside ServiceRadar with SRQL-backed Apache Arrow data frames, maps, popups, and local hot module reloading:

```bash
npm create @carverauto/dashboard@latest my-dashboard -- --template react-map
cd my-dashboard
npm ci
npm run dev
```

Run `npm run validate` before uploading and `npx serviceradar-cli dashboard publish` to publish a signed package. Docs: [developer.serviceradar.cloud/docs/v2/dashboard-sdk](https://developer.serviceradar.cloud/docs/v2/dashboard-sdk).

## Helm & ArgoCD Reference

**Chart URL:** `oci://ghcr.io/carverauto/charts/serviceradar`

- Chart versions look like `1.15.1`; image tags look like `v1.15.1`.
- Published images pull anonymously (`image.registryPullSecret` defaults to `""`).
- Leaving `global.imageTag` empty (the default) pairs every first-party image (except digest-pinned `serviceradar-cnpg`) with `--version`. If you set `global.imageTag`, it must be `v<chart-version>`.

To inspect default values or run staging/mutable images:

```bash
helm show values oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> > default-values.yaml

# Mutable staging/dev images only
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  -n serviceradar --create-namespace \
  --set global.imageTag="latest" \
  --set global.imagePullPolicy="Always"
```

### Enabling StarRocks on Kubernetes

Deploy a StarRocks cluster with the [StarRocks Kubernetes operator](https://github.com/StarRocks/starrocks-kubernetes-operator) (tested profiles live in [k8s/starrocks/](k8s/starrocks/)), then point the chart at its frontend in `my-values.yaml`. Set `catalog.fePasswordSecretName` to a Secret in the ServiceRadar namespace containing the Frontend root password under key `password` (see [Frontend root password](k8s/starrocks/README.md#frontend-root-password)). For `sharedData`, `secretName` holds `access_key_id` and `secret_access_key`.

```yaml
analytics:
  starrocks:
    enabled: true
    profile: sharedData          # or sharedNothing for local disks
    fe:
      service: starrocks-fe-service.starrocks.svc
    catalog:
      fePasswordSecretName: starrocks-fe-root-password
    sharedData:
      objectStorageBucket: serviceradar-warehouse
      objectStorageEndpoint: https://s3.example.com
      objectStorageRegion: us-east-1
      secretName: starrocks-object-store
```

### ArgoCD

Use `ghcr.io/carverauto/charts` as `repoURL` (without the `oci://` prefix):

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: serviceradar
  namespace: argocd
spec:
  destination:
    server: https://kubernetes.default.svc
    namespace: serviceradar
  source:
    repoURL: ghcr.io/carverauto/charts
    chart: serviceradar
    targetRevision: "<chart-version>"
```

## Verifying Published Images

ServiceRadar publishes Cosign-signed images to `ghcr.io/carverauto`. The public verification key is in [docs/cosign.pub](docs/cosign.pub). See [Verifying published images](docs/sigstore/README.md#verifying-published-images) for verification commands (including keyless), [release publishing](docs/RELEASE_PUBLISHING.md) for promotion details, and [managed component certificates](docs/managed-component-certificates.md) for enrollment and rotation.

## Resources, Hosted Cloud, and Migration

- **Documentation**: [docs.serviceradar.cloud](https://docs.serviceradar.cloud)
- **Introduction & Architecture**: [docs.serviceradar.cloud/docs/intro](https://docs.serviceradar.cloud/docs/intro)
- **Self-Hosted Quickstart**: [docs.serviceradar.cloud/docs/quickstart](https://docs.serviceradar.cloud/docs/quickstart)
- **Cloud Quickstart**: [docs.serviceradar.cloud/docs/cloud-quickstart](https://docs.serviceradar.cloud/docs/cloud-quickstart)
- **Developer Portal & SDKs**: [developer.serviceradar.cloud](https://developer.serviceradar.cloud)
- **Hosted Cloud & Commercial Support**: [serviceradar.cloud/solutions/hosted-serviceradar-cloud](https://serviceradar.cloud/solutions/hosted-serviceradar-cloud) or [request a demo](https://serviceradar.cloud/request-demo)
- **Migrating from another NMS**: [Migrating from PRTG](./docs/docs/migrate-from-prtg.md), [Migrating from LibreNMS](./docs/docs/migrate-from-librenms.md), and [Migrating from Zabbix](./docs/docs/migrate-from-zabbix.md) (also published on [docs.serviceradar.cloud](https://docs.serviceradar.cloud)).

## Contributing

Contributions are welcome. Open a Pull Request or join [Discord](https://discord.gg/dhaNgF9d3g).

## License

Self-hosted ServiceRadar core is free and open source under the Apache License 2.0 (no per-sensor or per-camera licensing fees). See [LICENSE](LICENSE) for details.

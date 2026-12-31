---
title: ServiceRadar Quickstart
description: Evaluate ServiceRadar on a Synology NAS or install with Docker Compose or Helm. Sign in, check your agent and verify data with SRQL.
---

# ServiceRadar Quickstart

Go from zero to a running ServiceRadar stack with ingested data in minutes. Each step links to deeper operational guides when you need them.

:::tip ServiceRadar Cloud (hosted SaaS)
If you are onboarding a **hosted** environment rather than running the stack yourself, follow the [Cloud Quickstart](./cloud-quickstart.md) instead. Platform TLS and agent mTLS are provisioned for you on Cloud; you enroll hosts with a [UI onboarding package](./edge-agent-onboarding.md#3-enroll-the-host).
:::

## 1. Install ServiceRadar

### Synology NAS evaluation

For a fresh install, choose an SPK whose Package Center description lists
**HTTPS on port 18443**. DSM sets up the web portal and runs the stack
with a bundled agent. You can install, sign in and return to ServiceRadar
in your browser without SSH or a manual reverse proxy.

**Before installing**

- Use an x86_64 NAS with DSM 7.2.1-69057 or later. Install **Container Manager**
  (20.10.23-1432 or later) and **Web Station** (4.x recommended).
  Stop if the NAS already has a ServiceRadar project or old ServiceRadar volumes.
- Start with 4 CPU cores and 8 GiB of RAM. Allow at least 36 GiB for NATS
  alone, plus space for images, databases, logs and backups. The NAS needs
  access to GHCR, Docker Hub and Alpine mirrors.
- Open DSM over HTTPS using a NAS name covered by a certificate your browser
  trusts. Restrict TCP `18443` to trusted clients on your network and keep it
  off the internet. Check that this port and the private HTTP backend
  address `127.0.0.1:18080` are free on the NAS.

**Install and sign in**

1. In a stable [GitHub release](https://github.com/carverauto/serviceradar/releases),
   [download and verify](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md#verify-a-download)
   `ServiceRadar-<version>-0001.spk`. The SPK has no DSM signature.
   Keep DSM signature checks and trust settings intact.
2. In **Package Center > Manual Install**, select the SPK and check the
   description for port `18443`. Choose and save a password for
   `root@localhost` in the wizard. Start **ServiceRadar**.
3. In **Package Center > Installed > ServiceRadar**, click **Open**.
   You can also bookmark `https://nas.example.com:18443/` with your NAS
   name in place of `nas.example.com`. If the browser shows a certificate
   warning, fix the name or certificate before signing in.
4. Sign in as `root@localhost` with the wizard password. Check that the
   bundled agent is connected under **Agents**. The password stays out of
   container logs. Continue with [Verify Data with SRQL](#4-verify-data-with-srql).

If startup takes a few minutes, check the project in **Container Manager**.
Setup jobs should stop with exit code `0`. To end the trial, stop ServiceRadar
in Package Center. Uninstall keeps data by default.

**Older and custom packages.** The first published SPK, v1.16.9, and custom
private builds listen on the NAS loopback address. Follow the
[private package instructions](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md#private-packages)
for those builds. For v1.16.8,
[build from the verified Compose archive](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md#build).
The [Synology guide](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md)
covers remote agents, ingestion listeners and native NAS monitoring.

### Option A: Docker Compose (fastest local install)

Prerequisites: Docker Engine 20.10+ with Docker Compose v2, 8 GB+ RAM, and 50 GB+ free disk (default `small` JetStream profile reserves 30 GB).

```bash
git clone https://github.com/carverauto/serviceradar.git
cd serviceradar

docker compose pull
docker compose up nats-creds-init
docker compose up -d
```

Optional environment variables in `.env` before starting:
- `APP_TAG=v1.15.1` to pin a specific release instead of `latest`.
- `SERVICERADAR_HOST=<host-ip-or-fqdn>` and `GATEWAY_PUBLIC_BIND=0.0.0.0` if remote agents will connect to this host.
- `ELIXIR_ERL_OPTIONS="+fnu +JMsingle true"` on Apple Silicon Macs running `linux/amd64` images under Rosetta 2 (see [Docker Setup](./docker-setup.md#apple-silicon-with-rosetta-2)).

Verify that core services are running and healthy:

```bash
docker compose ps
```

Wait until `cnpg`, `dgraph`, `core-elx`, `agent-gateway`, `agent`, `web-ng`, and `caddy` report `Up` (and `healthy` where healthchecks are configured). One-shot bootstrap containers (`nats-creds-init`, `nats-account-limits`, `nats-config-init`, `cert-generator`, `cert-permissions-fixer`, `config-updater`, `core-elx-migrations`, `dgraph-migrate`) exit `0` when finished.

### Option B: Kubernetes (Helm OCI)

#### 1. Cluster administrator prepares the namespace

- Create the release namespace with `kubectl create namespace serviceradar` if it is missing.
- Install the [CloudNativePG operator](https://github.com/cloudnative-pg/charts/tree/main/charts/cloudnative-pg) with its CRDs and RBAC if the cluster does not already have it. Verify that it watches `serviceradar`. Run `kubectl api-resources --api-group=postgresql.cnpg.io` and check for namespaced `Cluster` and `Pooler` resources at `postgresql.cnpg.io/v1`.
- Provide the `encrypted` StorageClass for CNPG and NATS or set `global.storage.encryptedStorageClassName` to your encrypted class. Agent and Dgraph claims use the default class. The agent gateway requests a `LoadBalancer` Service by default.
- Grant the installer permission in `serviceradar` to manage those CNPG resources, Deployments, StatefulSets, Jobs, Services, ConfigMaps, Secrets, PVCs, NetworkPolicies, PodDisruptionBudgets, ServiceAccounts, Roles and RoleBindings. The installer must be able to grant the chart's ServiceAccounts access to read Pods, Services and Endpoints, manage bootstrap Secrets and scale Deployments on upgrade.

#### 2. Namespace installer deploys ServiceRadar

Use the namespace the administrator prepared. Leave `cnpg.namespace` and `dgraph.namespaceOverride` unset. Review these options with the administrator before enabling them. They are off by default and can require or grant access across namespaces or cluster-wide.

| Option | Extra access when enabled |
| --- | --- |
| `k8sInventory.enabled`, `trivySidecar.enabled` | Each creates a ClusterRole and ClusterRoleBinding. |
| `argocdImageUpdater.pullSecretReader.enabled` | A RoleBinding in the release namespace lets the Image Updater ServiceAccount (in `argocd` by default) read the registry pull Secret. |
| `gatewayApi.enabled` | Managed mode creates a cluster-wide GatewayClass and requires Gateway API and Envoy Gateway. |
| `dgraph.backups.nfs.enabled` | Full or incremental NFS backups create a PersistentVolume. |
| `networkPolicy.enabled`, `networkPolicy.calicoLogDenied.enabled` | With `networkPolicy.egress.allowKubeAPIServer=true` (default), Helm reads the `kubernetes` Service and Endpoints in `default`. |

Keep Helm hooks enabled. They need DNS and Kubernetes API access to generate Secrets, certificates and NATS credentials. Post-install hooks initialize Dgraph. If you enable network policies, set `networkPolicy.ingress.cnpgOperator.namespace` to the operator's namespace (default `cnpg-system`).

To apply your own settings, append `-f my-values.yaml` to the install command.

```bash
chart=oci://ghcr.io/carverauto/charts/serviceradar
version=$(helm show chart "$chart" | awk '/^version:/ {print $2}')
helm upgrade --install serviceradar "$chart" -n serviceradar --version "${version:?Check the chart version}"
```

Leave `global.imageTag` unset to use the chart's matching images. See [Helm Configuration](./helm-configuration.md) for production values and [StarRocks](https://github.com/carverauto/serviceradar/blob/staging/k8s/starrocks/README.md) if you plan to collect NetFlow/sFlow/IPFIX.

### Option C: ServiceRadar Cloud

Use the [Cloud Quickstart](./cloud-quickstart.md) for control-plane network access, SSO, RPM/DEB agent packages, and hosted collectors.

## 2. Retrieve the Admin Password and Sign In

Docker Compose:

```bash
docker compose logs config-updater | grep "Password:"
```

Open `http://localhost` (or `https://localhost` using the generated self-signed cert) and sign in with:
- **Email:** `root@localhost`
- **Password:** the value printed by `config-updater`

Kubernetes (Helm):

```bash
kubectl get secret serviceradar-secrets -n serviceradar \
  -o jsonpath='{.data.admin-password}' | base64 -d
```

Optional day-1 settings:
- **Authentication / SSO:** Configure Direct SSO (OIDC) or Gateway Proxy under **Settings -> Authentication** ([Authentication](./auth-configuration.md)) and map groups under **Settings -> Authorization** ([Group Permission Mapping](./group-permission-mapping.md)).
- **Outbound Mail:** Configure SMTP under **Settings -> Mail** ([Outbound Mail](./outbound-mail.md)) for alert email, reports, and password resets. Do not put mailbox passwords in Helm values.

:::note Automated TLS and agent enrollment
Standard Docker Compose, Helm, and Cloud installs auto-generate service TLS and agent credentials. Enroll additional edge agents using a [UI onboarding package](./edge-agent-onboarding.md#3-enroll-the-host) rather than creating CAs by hand. Custom CA deployments are documented in [TLS & mTLS](./tls-security.md).
:::

## 3. Get Your First Data in 5 Minutes

The Docker Compose stack ships with a local `agent` (`docker-agent`) already enrolled against `agent-gateway`. Confirm it is reporting, then add one active or passive source:

### A. Confirm the built-in local agent

Check the agent logs and wait ~60 seconds for the first status and metric cycle:

```bash
docker compose logs --tail=50 agent
```

### B. Add a network sweep or SNMP profile

1. **Network sweep (fastest device discovery):** Open **Settings -> Sweep Profiles** (`/settings/networks`), create a profile targeting a reachable lab or management subnet (for example `192.0.2.0/24`), and assign it to `docker-agent` (or your enrolled edge agent).
2. **SNMP polling (interface and device metrics):** Store your SNMPv2c community string or SNMPv3 credentials under **Settings -> System -> Security -> Credentials and Rules** (`/settings/networks/credentials`), then create an SNMP profile under **Settings -> SNMP Profiles** (`/settings/snmp`) referencing that credential. See [SNMP Ingest Guide](./snmp.md) for polling intervals, MIB uploads, and trap collection (`--profile snmp-traps` in Compose).

### C. Or send logs and OTLP telemetry

- **Syslog:** Point a device or test sender at UDP or TCP port `514` on your `log-collector` host. See [Syslog Ingest Guide](./syslog.md).
- **OpenTelemetry (OTLP):** Export traces, logs, or metrics to `log-collector` port `4317` (gRPC). Note that Docker Compose enforces client-certificate auth on `4317` by default; see [OTEL Ingest Guide](./otel.md) for extracting the local CA/client certs or relaxing `client_auth` in local dev.

## 4. Verify Data with SRQL

Open the web UI and run these queries in the SRQL query bar (or check **Devices** at `/devices` and **Observability** at `/observability/logs`):

```srql
in:devices limit:20
```

Confirm discovered or enrolled devices appear (at minimum your local agent or swept subnet targets).

```srql
in:logs time:last_1h limit:20
```

Confirm syslog, OTLP, or internal platform logs are arriving.

```srql
in:timeseries_metrics time:last_1h limit:20
```

Confirm numeric metrics from agents, SNMP, or OTLP are stored.

For deeper query examples, read the [SRQL Tutorial](./srql-tutorial.md) and [SRQL Cookbook](./srql-cookbook.md). For JetStream and database diagnostics, see [Tools Pod](./tools.md) (Kubernetes) or `docker compose ps` / `docker compose logs` (Compose).

## 5. Next Steps

- **Additional edge agents:** Enroll remote Linux/edge hosts with [Edge Agent Onboarding](./edge-agent-onboarding.md).
- **Flows and BGP:** Enable the optional StarRocks warehouse plus `flow-collector` ([NetFlow](./netflow.md)) and `bmp-collector` ([BGP Routing](./bgp-routing.md)).
- **Inventory integrations:** Connect [NetBox](./netbox.md), [Armis](./armis.md), [Proxmox](./proxmox.md), or [Ansible](./ansible.md).
- **Alerting:** Build rules with the [Rule Builder](./rule-builder.md) and page Slack, Discord, email, or webhooks via [Notifications Quickstart](./notification-quickstart.md).
- **Troubleshooting:** Check the [Troubleshooting Guide](./troubleshooting-guide.md) if containers fail healthchecks or queries return empty results.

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

Use this path for a fresh installation on an x86_64 NAS with DSM
7.2.1-69057 or later and Container Manager 20.10.23-1432 or later. Package
Center manages the stack and its bundled agent. Choose this path **or** a
standalone Compose installation. Stop here if the NAS already has a
ServiceRadar installation or old ServiceRadar Docker volumes.

Start with 4 CPU cores and 8 GiB of RAM. Allow at least 36 GiB for NATS
alone, plus space for images, databases, logs and backups. The NAS needs
access to GHCR, Docker Hub and Alpine mirrors. Check that loopback port
`18080` is free and that your SSH account can forward to it.

1. Choose a stable [GitHub release](https://github.com/carverauto/serviceradar/releases).
   If it includes `ServiceRadar-<version>-0001.spk`, download it and its
   `.spk.sha256` file, `SHA256SUMS` and `SHA256SUMS.sigstore.json` from that
   release. [Verify the download](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md#verify-a-download)
   on your workstation. For v1.16.8 and earlier releases without an SPK,
   [build it from the verified Compose archive](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md#build).
   The SPK has no DSM signature. Keep DSM signature and trust settings intact.
2. In **Package Center > Manual Install**, select the verified
   `ServiceRadar-<version>-0001.spk`. Choose and save a password for
   `root@localhost` in the wizard. Start **ServiceRadar**. Container Manager
   may show stopped setup jobs. Check that they exited successfully.
3. On your workstation, replace the SSH user and host below. Leave the
   tunnel open while you use ServiceRadar.

   ```sh
   ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18080:127.0.0.1:18080 user@nas.example.com
   ```

4. Wait for [readiness](http://127.0.0.1:18080/health/ready) to return
   HTTP 200. Open [ServiceRadar](http://127.0.0.1:18080), sign in as
   `root@localhost` with the wizard password and check that the bundled
   agent is connected under **Agents**. The password stays out of container logs.

Continue with [Verify Data with SRQL](#4-verify-data-with-srql). The default
SPK publishes only the local web port. Use the
[Synology guide](https://github.com/carverauto/serviceradar/blob/staging/build/packaging/synology/README.md)
for remote agents, ingestion listeners or native NAS monitoring. To end the
trial, stop ServiceRadar in Package Center. Uninstall keeps data by default.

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

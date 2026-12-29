---
id: falco
title: Falco
sidebar_label: Falco
---

# Falco Integration

Stream Falco runtime security events into ServiceRadar via NATS JetStream using Falcosidekick with mTLS authentication. Falcosidekick also exports OTLP metrics to the ServiceRadar log collector.

Falcosidekick should use the dedicated shared cert files:
- `/etc/serviceradar/certs/root.pem`
- `/etc/serviceradar/certs/falcosidekick.pem`
- `/etc/serviceradar/certs/falcosidekick-key.pem`

## Architecture

```
┌─────────┐     ┌───────────────┐     ┌──────────────────┐     ┌──────────────┐
│  Falco   │────▶│ Falcosidekick │────▶│ NATS JetStream   │────▶│ ServiceRadar │
│ DaemonSet│     │  (Helm)       │     │ events/falco.logs │     │  Pipeline    │
└─────────┘     └───────────────┘     └──────────────────┘     └──────────────┘
                  │
                  └──▶ OTLP Metrics ──▶ ServiceRadar Log Collector
```

- **Falco** detects suspicious syscalls and k8s audit events on each node.
- **Falcosidekick** forwards events to NATS (mTLS) and exports OTLP metrics.
- The **ServiceRadar telemetry writer** writes every valid Falco JSON payload
  as both a raw log and a promoted OCSF event in the active telemetry store:
  `serviceradar.logs` and `serviceradar.events` when StarRocks is enabled, or
  `platform.logs` and `platform.ocsf_events` in CNPG when StarRocks is disabled.
- **Core** evaluates `Critical` and higher promoted events with a seeded
  stateful alert rule and stores alert incidents in CNPG (`platform.alerts`).

## Incident-Based Alerting

Falco alerting is incident-based rather than one-alert-per-event:

- Repeated critical detections for the same Falco rule and host update one active alert incident.
- The active alert records duplicate metadata such as occurrence count, first seen, last seen, and grouping values.
- Immediate notification attempts happen on incident creation and then follow the rule's cooldown and renotify settings.
- Raw Falco logs and promoted OCSF events are still stored individually for audit and investigation.

The default seeded Falco incident rule groups by `rule` and `hostname`, uses a 5-minute cooldown, and renotifies long-lived incidents every 6 hours.

Operators can review and tune these settings in **Settings → Events → Alerts** by editing the Falco stateful alert rule.

## Prerequisites

1. **Falco** installed as a DaemonSet (via Helm).
2. **ServiceRadar** stack running with NATS, log-collector, and tools pods.
3. ServiceRadar mTLS certificates available in the cluster, mounted from the
   `serviceradar-runtime-certs` secret. The expected files are:
   - `/etc/serviceradar/certs/root.pem`
   - `/etc/serviceradar/certs/falcosidekick.pem`
   - `/etc/serviceradar/certs/falcosidekick-key.pem`
4. Helm repos configured:

```bash
helm repo add falcosecurity https://falcosecurity.github.io/charts
helm repo update
```

The examples below use `<namespace>` for the ServiceRadar namespace and
`<release-name>` for the Falcosidekick Helm release. Substitute the values that
match your environment.

## Kubernetes Setup With Helm

Use this path when Falco and ServiceRadar run in Kubernetes. The ServiceRadar
Helm chart generates the runtime certificates that Falcosidekick uses for NATS
and OTLP mTLS.

### Step 1: Create a Falcosidekick Collector Package

#### Via the UI

1. Navigate to **Settings > Edge Ops > Collectors**.
2. Click **New Collector**.
3. Select **Falcosidekick (Falco)** as the collector type.
4. Set the **Site** to your cluster/namespace.
5. Click **Create Collector**.
6. Download the bundle — it contains Helm values, a deploy script, and NATS credentials metadata.

#### Via the API

```bash
curl -X POST https://your-instance.serviceradar.cloud/api/admin/collectors \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "collector_type": "falcosidekick",
    "site": "<namespace>",
    "config_overrides": {
      "namespace": "<namespace>",
      "release_name": "<release-name>"
    }
  }'
```

### Step 2: Verify The Shared Event Stream

Falcosidekick publishes to `falco.logs`. ServiceRadar stores that subject in
the shared `events` JetStream stream and the Rust telemetry writer consumes it from
there. Confirm the stream includes `falco.logs` before sending test events:

```bash
kubectl -n <namespace> exec deploy/serviceradar-tools -- \
  nats --context serviceradar stream info events
```

Do not create a separate `falco_events` stream for `falco.>`. That overlaps
with the shared `events` stream in current ServiceRadar installs and prevents
durable consumer setup.

If `falco.logs` is missing from the stream subjects, update the ServiceRadar
Helm release or collector bundle so the shared `events` stream is reconciled
with the full subject set. Avoid one-off `stream edit --subjects` commands
unless you pass the complete existing subject list, because that command can
replace the stream subjects.

### Step 3: Deploy With The Bundle

Download and extract the bundle, then run the deploy script:

```bash
# Download and extract
SR_TOKEN="${SERVICERADAR_DOWNLOAD_TOKEN:-}"
if [ -z "$SR_TOKEN" ]; then
  read -rsp "Download token: " SR_TOKEN
  echo
fi

curl -fsSL -X POST \
  -H "x-serviceradar-download-token: ${SR_TOKEN}" \
  "https://your-instance.serviceradar.cloud/api/collectors/<ID>/bundle" | tar xzf -

cd collector-package-*/

# Deploy (verifies runtime cert secret + helm upgrade)
./deploy.sh
```

#### Bundle Contents

```
collector-package-<id>/
├── creds/
│   └── nats.creds            # NATS credentials (for future .creds auth)
├── falcosidekick.yaml         # Helm values
├── deploy.sh                  # Automated deploy script
└── README.md
```

#### What `deploy.sh` Does

1. Verifies the shared Kubernetes secret `serviceradar-runtime-certs` exists in the target namespace
2. Runs `helm upgrade --install` with the generated `falcosidekick.yaml` values

#### Manual Deploy

If you prefer to deploy manually:

```bash
# Confirm the shared runtime cert secret exists
kubectl get secret serviceradar-runtime-certs \
  --namespace <namespace>

# Deploy Falcosidekick
helm upgrade --install <release-name> falcosecurity/falcosidekick \
  --namespace <namespace> \
  --set podSecurityContext.runAsUser=1234 \
  --set podSecurityContext.fsGroup=1234 \
  --set securityContext.allowPrivilegeEscalation=false \
  --set securityContext.runAsNonRoot=true \
  --set securityContext.capabilities.drop[0]=ALL \
  --set securityContext.seccompProfile.type=RuntimeDefault \
  -f falcosidekick.yaml
```

If the collector bundle is not available, you can configure NATS, OTLP metrics,
and the ServiceRadar cert mounts inline instead of using a values file:

```bash
helm upgrade --install <release-name> falcosecurity/falcosidekick \
  --namespace <namespace> \
  --reuse-values \
  --set podSecurityContext.runAsUser=1234 \
  --set podSecurityContext.fsGroup=1234 \
  --set securityContext.allowPrivilegeEscalation=false \
  --set securityContext.runAsNonRoot=true \
  --set securityContext.capabilities.drop[0]=ALL \
  --set securityContext.seccompProfile.type=RuntimeDefault \
  --set-string config.nats.hostport=nats://serviceradar-nats:4222 \
  --set config.nats.mutualtls=true \
  --set config.nats.checkcert=true \
  --set-string config.nats.subjecttemplate='falco.<priority>.<rule>' \
  --set-string config.nats.minimumpriority=debug \
  --set-string 'config.templatedfields.serviceradar\.agent_id={{ with index . "k8s.node.name" }}agent-{{ . }}{{ end }}' \
  --set-string config.tlsclient.cacertfile=/etc/serviceradar/certs/root.pem \
  --set-string config.mutualtlsclient.cacertfile=/etc/serviceradar/certs/root.pem \
  --set-string config.mutualtlsclient.certfile=/etc/serviceradar/certs/falcosidekick.pem \
  --set-string config.mutualtlsclient.keyfile=/etc/serviceradar/certs/falcosidekick-key.pem \
  --set-string config.otlp.metrics.endpoint=https://serviceradar-log-collector:4317 \
  --set-string config.otlp.metrics.protocol=grpc \
  --set config.otlp.metrics.checkcert=true \
  --set-string config.otlp.metrics.minimumpriority=debug \
  --set-string config.otlp.metrics.extraenvvars.OTEL_EXPORTER_OTLP_METRICS_CERTIFICATE=/etc/serviceradar/certs/root.pem \
  --set-string config.otlp.metrics.extraenvvars.OTEL_EXPORTER_OTLP_METRICS_CLIENT_CERTIFICATE=/etc/serviceradar/certs/falcosidekick.pem \
  --set-string config.otlp.metrics.extraenvvars.OTEL_EXPORTER_OTLP_METRICS_CLIENT_KEY=/etc/serviceradar/certs/falcosidekick-key.pem \
  --set extraVolumes[0].name=serviceradar-certs \
  --set extraVolumes[0].secret.secretName=serviceradar-runtime-certs \
  --set-string 'extraVolumes[0].secret.items[0].key=root.pem' \
  --set-string 'extraVolumes[0].secret.items[0].path=root.pem' \
  --set-string 'extraVolumes[0].secret.items[1].key=falcosidekick.pem' \
  --set-string 'extraVolumes[0].secret.items[1].path=falcosidekick.pem' \
  --set-string 'extraVolumes[0].secret.items[2].key=falcosidekick-key.pem' \
  --set-string 'extraVolumes[0].secret.items[2].path=falcosidekick-key.pem' \
  --set extraVolumeMounts[0].name=serviceradar-certs \
  --set extraVolumeMounts[0].mountPath=/etc/serviceradar/certs \
  --set extraVolumeMounts[0].readOnly=true

kubectl -n <namespace> rollout status deploy/<release-name>
```

The `falcosecurity/falcosidekick` chart is versioned independently of
ServiceRadar. Pin a `--version` only if you need a reproducible deploy; check
the [chart repo](https://github.com/falcosecurity/charts) for the current
release.

Important:

- Use `https://serviceradar-log-collector:4317` for OTLP gRPC TLS.
  A plaintext `http://...:4317` endpoint will typically fail with
  `unexpected EOF`.
- Use the service name `serviceradar-log-collector` — it matches the cert SANs
  in the ServiceRadar default certificates.

### Device Correlation

ServiceRadar promotes Falco events to OCSF Detection Finding events and ties
them to inventory devices by checking these fields in order:

1. `serviceradar.device_uid` or `device_uid` from Falcosidekick custom or templated fields.
2. `serviceradar.agent_id` or `agent_id` from Falcosidekick custom or templated fields.
3. Falco host, node, or host IP fields when they match exactly one inventory device.

The generated collector bundle includes this default templated field:

```yaml
config:
  templatedfields:
    serviceradar.agent_id: '{{ with index . "k8s.node.name" }}agent-{{ . }}{{ end }}'
```

That works when ServiceRadar agent IDs follow the `agent-<node-name>` convention.
If your deployment uses a different naming convention, change the template or
set a static `serviceradar.device_uid` only when the Falcosidekick instance is
dedicated to one device. Do not rely on hostnames alone if duplicate or stale
inventory devices can share a name.

### Step 4: Configure Falco To Forward Events

If Falco only writes to stdout/syslog, Falcosidekick will only receive `/test`
traffic and no live Falco events. Falco must have HTTP + JSON output enabled and
pointed at Falcosidekick:

```bash
helm upgrade -n falco falco falcosecurity/falco \
  --reuse-values \
  --set falco.json_output=true \
  --set falco.http_output.enabled=true \
  --set-string falco.http_output.url=http://<release-name>.<namespace>.svc.cluster.local:2801/
```

Wait for the rollout:

```bash
kubectl -n falco rollout status ds/falco
```

As with Falcosidekick, the `falcosecurity/falco` chart is versioned
independently — check the chart repo for the current version if you need to pin
one.

### Step 5: Verify End-to-End

### Check Falcosidekick Logs

```bash
kubectl -n <namespace> logs deploy/<release-name> --tail=20
```

Look for:
- `Enabled Outputs: [NATS OTLPMetrics]`
- `NATS - Publish OK`

### Send a Test Event

```bash
kubectl -n <namespace> exec deploy/serviceradar-tools -- \
  curl -s -X POST -o /dev/null -w '%{http_code}\n' \
  http://<release-name>:2801/test
```

Expected: `200`

### Subscribe to Falco Events

```bash
kubectl -n <namespace> exec deploy/serviceradar-tools -- \
  nats --context serviceradar sub 'falco.logs'
```

### Verify Promoted OCSF Events

Every valid Falco JSON payload (including `Notice`, `Informational`, and
`Debug`) is written as both a raw log and a promoted OCSF event. Telemetry is
written only to the active telemetry store: check StarRocks when
`analytics.starrocks.enabled` is `true` (CNPG telemetry tables do not receive
new rows), or CNPG when StarRocks is disabled.

On StarRocks-enabled deployments (`serviceradar.events`):

```bash
mysql -h <STARROCKS_FE_HOST> -P 9030 -u root -p \
  -e "SELECT \`time\`, severity, status, message, log_name FROM serviceradar.events WHERE log_provider = 'falco' ORDER BY \`time\` DESC LIMIT 20;"
```

On CNPG-only deployments (`platform.ocsf_events`):

```bash
kubectl -n <namespace> exec cnpg-1 -- psql -U serviceradar -d serviceradar \
  -c "SELECT time, severity, status, message, log_name FROM platform.ocsf_events WHERE log_provider = 'falco' ORDER BY time DESC LIMIT 20;"
```

### Verify Raw Log Persistence

On StarRocks-enabled deployments (`serviceradar.logs`):

```bash
mysql -h <STARROCKS_FE_HOST> -P 9030 -u root -p \
  -e "SELECT \`timestamp\`, severity_text, body, source FROM serviceradar.logs WHERE source = 'falco' ORDER BY \`timestamp\` DESC LIMIT 20;"
```

On CNPG-only deployments (`platform.logs`):

```bash
kubectl -n <namespace> exec cnpg-1 -- psql -U serviceradar -d serviceradar \
  -c "SELECT timestamp, severity_text, body, source FROM platform.logs WHERE source = 'falco' ORDER BY timestamp DESC LIMIT 20;"
```

### Verify Alert Incidents (Critical/Fatal)

The seeded Falco stateful alert rule triggers on `Critical` and higher promoted
events (`Critical`, `Alert`, and `Emergency`) and always stores alert incidents
in CNPG (`platform.alerts`), even when StarRocks is enabled:

```bash
kubectl -n <namespace> exec cnpg-1 -- psql -U serviceradar -d serviceradar \
  -c "SELECT id, severity, title, status, metadata->>'incident_occurrence_count' AS occurrences, metadata->>'incident_last_seen_at' AS last_seen FROM platform.alerts ORDER BY created_at DESC LIMIT 20;"
```

### Trigger a Real Falco Event

Execute into a pod to trigger Falco's `Terminal shell in container` rule:

```bash
kubectl exec -it deployment/some-app -- /bin/sh
```

You should see the event arrive on the `falco.logs` subject within seconds.

### Check OTLP Metrics

```bash
kubectl -n <namespace> exec deploy/serviceradar-tools -- \
  nats --context serviceradar sub 'otel.metrics.raw'
```

### Verify the Collector Sees OTLP Metrics

```bash
kubectl -n <namespace> logs deploy/serviceradar-log-collector --since=10m | \
  grep -E 'OTEL metrics export request|published raw OTLP metrics'
```

## Docker Compose Setup

Use this path when the ServiceRadar control plane runs with `docker compose`.
Falco still needs to run on the host or in a Kubernetes cluster that has
kernel/runtime visibility; the Compose stack acts as the NATS, telemetry
storage (CNPG by default, or StarRocks when started with `--profile starrocks`
and `STARROCKS_ENABLED=true`), and UI sink.

### Step 1: Start ServiceRadar

Follow the [Docker Compose quick start](./docker-setup.md#quick-start) and
keep the default telemetry writer settings.

Regenerate certs if your `cert-data` volume was created before Falcosidekick
certs were available:

```bash
docker compose run --rm cert-generator
docker compose up -d nats core-elx
```

### Step 2: Verify The Shared Falco Subject

```bash
docker compose exec tools nats --context serviceradar stream info events
```

### Step 3: Run Falcosidekick Against Compose

Create `docker/compose/falcosidekick.compose.yaml`:

```yaml
config:
  nats:
    hostport: tls://nats:4222
    mutualtls: true
    checkcert: true
    subjecttemplate: 'falco.logs'
    minimumpriority: debug
  templatedfields:
    serviceradar.agent_id: '{{ with index . "k8s.node.name" }}agent-{{ . }}{{ end }}'
  tlsclient:
    cacertfile: /etc/serviceradar/certs/root.pem
  mutualtlsclient:
    cacertfile: /etc/serviceradar/certs/root.pem
    certfile: /etc/serviceradar/certs/falcosidekick.pem
    keyfile: /etc/serviceradar/certs/falcosidekick-key.pem
```

Create a dedicated volume containing only the three certificates used by
Falcosidekick. The copy runs as root so it can read the shared private key, then
hands the minimal volume to the Falcosidekick image's UID 1234:

```bash
docker volume create serviceradar_falcosidekick-certs
docker run --rm \
  -v serviceradar_cert-data:/source:ro \
  -v serviceradar_falcosidekick-certs:/dest \
  alpine:3.24 sh -ec '
    rm -rf /dest/*
    cp /source/root.pem /dest/root.pem
    cp /source/falcosidekick.pem /dest/falcosidekick.pem
    cp /source/falcosidekick-key.pem /dest/falcosidekick-key.pem
    chown -R 1234:1234 /dest
    chmod 0444 /dest/root.pem /dest/falcosidekick.pem
    chmod 0400 /dest/falcosidekick-key.pem
  '
```

Run the sidecar on the Compose network with only that volume mounted:

```bash
docker run --rm --name falcosidekick \
  --user 1234:1234 \
  --network serviceradar-net \
  -p 2801:2801 \
  -v serviceradar_falcosidekick-certs:/etc/serviceradar/certs:ro \
  -v "$PWD/docker/compose/falcosidekick.compose.yaml:/etc/falcosidekick/config.yaml:ro" \
  falcosecurity/falcosidekick:latest \
  -c /etc/falcosidekick/config.yaml
```

Point Falco at `http://127.0.0.1:2801/` if it runs on the Docker host, or at
`http://falcosidekick:2801/` from another container on `serviceradar-net`.

### Step 4: Verify Compose Ingestion

Check the JetStream stream and subject:

```bash
docker compose exec tools nats --context serviceradar stream info events
docker compose exec tools nats --context serviceradar sub 'falco.logs'
```

Then query the active telemetry store. On the default CNPG-only Compose stack
(`platform.ocsf_events` and `platform.logs`):

```bash
docker compose exec cnpg psql -U serviceradar -d serviceradar \
  -c "SELECT time, severity, message FROM platform.ocsf_events WHERE log_provider = 'falco' ORDER BY time DESC LIMIT 20;"
```

When running Compose with `--profile starrocks` and `STARROCKS_ENABLED=true`,
telemetry is written only to StarRocks (`serviceradar.events` and
`serviceradar.logs`):

```bash
docker compose exec starrocks mysql -h 127.0.0.1 -P 9030 -u root -p \
  -e "SELECT \`time\`, severity, message FROM serviceradar.events WHERE log_provider = 'falco' ORDER BY \`time\` DESC LIMIT 20;"
```

## Troubleshooting

### Only `/test` Events — No Live Falco Events

Check that Falco HTTP output is configured:

```bash
kubectl -n falco get cm falco -o jsonpath='{.data.falco\.yaml}' | \
  grep -E 'json_output|http_output|url:'
```

Required settings:
- `json_output: true`
- `http_output.enabled: true`
- `http_output.url` points to the Falcosidekick service

### NATS TLS Errors (`unknown authority`, `certificate required`)

- Verify cert files are mounted: `kubectl -n <namespace> exec deploy/<release-name> -- ls /etc/serviceradar/certs/`
- Ensure `config.nats.mutualtls=true` in the Helm values
- Ensure the pod is mounting `serviceradar-runtime-certs`
- Check that the CA trust chain matches the NATS server certificate
- Confirm the `config.mutualtlsclient.{certfile,keyfile,cacertfile}` paths and service DNS

### OTLP Exporter Shows `unexpected EOF` / `error reading server preface`

This is caused by using a plaintext endpoint (`http://...:4317`) against the
TLS gRPC listener.

- Use `https://serviceradar-log-collector:4317` (not `http://`)
- Use the service name that matches the cert SANs (e.g., `serviceradar-log-collector`)
- Provide the CA/client cert/key env vars shown in Step 2

### Events Not Arriving in ServiceRadar

1. Confirm Falco generates events: `kubectl -n falco logs ds/falco --tail=10`
2. Confirm Falcosidekick receives them: check for incoming payloads in Falcosidekick logs
3. Confirm NATS connectivity: `nats server check connection` from the tools pod

## Quick Sanity Commands

```bash
kubectl -n <namespace> get pods | grep falcosidekick
kubectl -n falco get pods | grep '^falco-'
kubectl -n <namespace> exec deploy/serviceradar-tools -- nats --context serviceradar stream ls
kubectl -n <namespace> exec deploy/serviceradar-tools -- nats --context serviceradar stream info events
```

## Helm Values Reference

The generated `falcosidekick.yaml` configures:

| Setting | Description |
|---------|-------------|
| `config.nats.hostport` | NATS server URL |
| `config.nats.mutualtls` | Enable mTLS authentication |
| `config.nats.subjecttemplate` | Subject pattern (`falco.logs`) |
| `config.mutualtlsclient.*` | Client cert, key, and CA paths |
| `config.otlp.metrics.*` | OTLP gRPC metrics export to log-collector |
| `extraVolumes` / `extraVolumeMounts` | Mount the cert secret into the pod |

# ServiceRadar Helm Chart

This chart packages the ServiceRadar demo stack for Helm-based installs.

Official chart location (OCI, GitHub Container Registry):
- Chart: `oci://ghcr.io/carverauto/charts/serviceradar`
- ArgoCD repoURL (no `oci://` prefix): `ghcr.io/carverauto/charts`

## Installation

### From Published OCI Chart (Recommended)

```bash
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> \
  -n serviceradar --create-namespace \
  -f my-values.yaml
```

`my-values.yaml` holds only your site overrides. The chart version is the
release version without the leading `v` (release `vX.Y.Z` is chart `X.Y.Z`).
First-party images default to `ghcr.io/carverauto` (set by `image.registry`),
and the chart and images pull anonymously, so no registry login is needed. To
pull from your own mirror, set `image.registry`, for example
`--set image.registry=registry.example.com/serviceradar`. Release packaging fills
`image.digests` from the verified image promotion receipt, so published chart
packages select exact first-party image contents. CNPG preserves its version tag
alongside its digest. The source chart keeps an empty digest map for development.
Older packages retain their original tag defaults.

A release chart is uploaded to the disposable build project and promoted only
after checking its protected image dependencies. Its `files/artifact-bundle.json`
records those dependency references for supported-release inventory. Packaging
uses a temporary copy and does not modify the release checkout.

To deliberately replace a component image, set its `image.digests.<service>` to
the desired digest. Changing its tag alone does not override a packaged digest;
clear that specific digest explicitly when a development tag override is intended.
Leave `global.imageTag` unset; if you do set it, it must be `v<chart-version>`,
or the templates drift from the images. To upgrade, rerun the same command with
the new `--version`.

### From Repository Checkout (Development)

Use a local chart path only when developing or testing chart changes:

```bash
helm upgrade --install serviceradar ./helm/serviceradar \
  -n serviceradar --create-namespace
```

Optional dev overrides to follow mutable tags on restart:
```bash
helm upgrade --install serviceradar ./helm/serviceradar \
  -n serviceradar --create-namespace \
  --set global.imageTag="latest" \
  --set global.imagePullPolicy="Always"
```

`latest` is not tied to the checkout's chart version, so the templates can
drift from the images. Never use it for an operator install.

### Hosted Tenant Runtime Baseline

Dedicated hosted tenant clusters use [values-tenant.yaml](values-tenant.yaml)
as the chart baseline rendered by the ServiceRadar control plane. See
[TENANT_RUNTIME.md](TENANT_RUNTIME.md) for the render-validation command and
hosted exposure model.

## Architecture

The chart deploys the following components:

| Component | Description | Port |
|-----------|-------------|------|
| Core | Central API and processing service | 8090 (HTTP), 50052 (gRPC) |
| Web-NG | Phoenix LiveView dashboard | 4000 |
| Agent | In-cluster Go agent | 50051 (gRPC) |
| Datasvc | KV store service | - |
| NATS | JetStream messaging | 4222, plus [optional MQTT](../../docs/docs/helm-configuration.md#native-nats-mqtt) |
| CNPG | App database cluster | 5432 |
| CNPG PgBouncer Pooler | Optional CNPG-managed connection pooler | 5432 |
| Dgraph | Topology graph (Zero + Alpha). Disable with `dgraph.enabled=false` and set `dgraph.external.host` to reuse an existing cluster. | 9080 (gRPC), 8080 (HTTP) |
| OTEL | Telemetry collector | - |

### Edge Agents

Edge agents (agents running outside the Kubernetes cluster) are Go binaries that communicate with Gateways via gRPC with mTLS. They are **not** deployed by this chart.

To deploy edge agents:
1. Use the onboarding API to generate agent configuration
2. Deploy the Go agent binary to target hosts
3. Agents connect to Gateways via gRPC on port 50052

**Security Model:**
- Edge agents communicate only via gRPC (no ERTS/Erlang distribution)
- See the [Erlang distribution TLS runbook](../../docs/agent-runbooks.md#kubernetes-erlang-distribution-tls) for control-plane transport settings and cutover.
- Default Kubernetes installs use deployment-managed certificates published into a Kubernetes Secret and mounted into workloads
- For legacy SPIRE installations, follow [Migrating off SPIRE](../../docs/docs/migrating-off-spire.md) before upgrading
- Isolation is enforced by deployment boundaries and database credentials

For detailed edge agent deployment, see the [Edge Agent Guide](../docs/docs/edge-agents.md).

## Configuration

### Add-on provisioning

The chart renders the `serviceradar-addon-capabilities` ConfigMap when core
and NATS are enabled and the release configures recording events or add-on
record consumers. It declares enabled capabilities without credentials.
`chart-version` identifies the chart and `consumer-identities` lists the
configured NATS consumer identities as a JSON array, including the built-in
recording-event forwarder when recording events are enabled. Check the consumer's
subject grants as well as its identity before provisioning.
See [managed component certificates](../../docs/managed-component-certificates.md#infrastructure-adoption)
for optional add-on certificate enrollment and the projection metadata.

The enabled capabilities are advertised as `addon-records: "v1"`,
`camera-recording-events: "v1"`, and `recording-evidence: "v1"`.

Set `cameraRecordingEvents.enabled`, `cameraRecordingEvents.maxBytes`,
`cameraRecordingEvents.replicas` and `cameraRecordingEvents.maxAge` to configure
the publisher, its JetStream reservation and how long the stream keeps an event
(30 days unless set). The chart ignores these environment variables in both
`core.extraEnv` and `core.extraEnvValueFrom`:

- `SERVICERADAR_CAMERA_RECORDING_EVENTS_ENABLED`
- `SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_BYTES`
- `SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_REPLICAS`
- `SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE`

See the [JetStream profile runbook](../../docs/nats-jetstream-profile-runbook.md#recording-stream-reservation)
for reservation defaults and decommissioning instructions.

For enabled Web NG, `web-ng-image` contains the `sha256:...` digest when the
image is pinned by digest. Verify the running workload against that digest before
provisioning. When the receipt lookup is enabled, `recording-evidence-profile`
declares the profile the provider must support. See the
[recording runtime guide](../../docs/nvr-runtime.md#signed-receipt-status-on-the-recording-timeline)
for receipt lookup configuration.

Pods labeled `serviceradar.io/dedicated-network-policy=true` need their own
ingress and egress policies. The chart-wide Kubernetes policy and Calico
egress policy exclude those pods even when their configured selectors match
all pods.

### Key Values

| Parameter | Description | Default |
|-----------|-------------|---------|
| `global.imageTag` | Override image tag for first-party components (not `serviceradar-cnpg`). Empty uses `v<appVersion>` from the chart; if set, it must equal `v<chart-version>` | `""` |
| `image.digests.<service>` | Component digest, overriding tags; populated in release packages | `{}` in source chart |
| `ingress.enabled` | Enable ingress for web UI | `false` |
| `ingress.host` | Hostname for ingress | `""` |
| `ingress.tls.secretName` | TLS secret name | `""` |
| `gatewayApi.syslog.enabled` | Render a Gateway API UDPRoute for syslog ingestion through a Gateway listener | `false` |
| `gatewayApi.syslog.parentRefs` | Parent Gateway listener refs for the syslog UDPRoute when `gatewayApi.mode=attach` | `[]` |
| `gatewayApi.agentGateway.enabled` | Render Gateway API TCPRoute resources for edge-agent gRPC and artifact traffic so the agent gateway can share the Gateway data-plane Service | `false` |
| `gatewayApi.agentGateway.envoyGatewayNamespace` | Envoy Gateway data-plane namespace admitted by the Gateway-mode agent-gateway NetworkPolicy | `envoy-gateway-system` |
| `networkPolicy.enabled` | Render Kubernetes/Calico network policies | `false` |
| `networkPolicy.podSelectorMatchAll` | Match all pods in the namespace before applying chart policy exclusions | `false` |
| `networkPolicy.ingress.allowSameNamespace` | Allow ingress from pods in the release namespace when NetworkPolicy is enabled | `true` |
| `networkPolicy.ingress.allowedNamespaces` | Additional namespace names allowed to initiate ingress | `[]` |
| `networkPolicy.ingress.allowedCIDRs` | Additional ingress CIDR allow list | `[]` |
| `networkPolicy.ingress.allowedPorts` | Application ingress ports allowed from same-namespace / allowed namespace / allowed CIDR peers. When the log collector's TCP listener is enabled, the chart also admits its port (`logCollector.tcpCollector.service.ports.syslog.targetPort`), so it need not be listed here | ServiceRadar defaults excluding ERTS |
| `networkPolicy.ingress.erts.enabled` | Render a separate EPMD / Erlang distribution ingress rule scoped to cluster-member pods | `true` |
| `networkPolicy.ingress.agentGatewayExternal.allowedCIDRs` | External CIDR allow list for the agent-gateway LoadBalancer ports | `["0.0.0.0/0"]` |
| `networkPolicy.ingress.flowCollectorExternal.allowedCIDRs` | External CIDR allow list for enabled non-ClusterIP NetFlow/IPFIX/sFlow collector ports | `["0.0.0.0/0"]` |
| `networkPolicy.ingress.logCollectorExternal.allowedCIDRs` | External CIDR allow list for enabled non-ClusterIP syslog collector ports | `["0.0.0.0/0"]` |
| `networkPolicy.ingress.trapdExternal.allowedCIDRs` | External CIDR allow list for enabled non-ClusterIP SNMP trap collector ports | `["0.0.0.0/0"]` |
| `networkPolicy.ingress.bmpCollectorExternal.allowedCIDRs` | External CIDR allow list for enabled non-ClusterIP BMP collector ports | `["0.0.0.0/0"]` |
| `networkPolicy.egress.allowDNS` | Allow DNS to kube-system (53/TCP+UDP) | `true` |
| `networkPolicy.egress.allowKubeAPIServer` | Allow egress to the kube-apiserver endpoints (via Helm lookup) | `true` |
| `networkPolicy.egress.allowDefaultNamespace` | Allow egress to the `default` namespace (Kubernetes API) | `true` |
| `networkPolicy.egress.allowSameNamespace` | Allow egress to pods in the release namespace | `true` |
| `networkPolicy.egress.allowedCIDRs` | Additional egress CIDR allow list | `[]` |
| `networkPolicy.calicoLogDenied.enabled` | Render Calico policy to log denied egress | `false` |
| `networkPolicy.calicoLogDenied.selector` | Calico selector for matching pods | `app.kubernetes.io/part-of == 'serviceradar'` |
| `networkPolicy.calicoLogDenied.order` | Calico policy order (lower is higher priority) | `1000` |
| `gobgp.api.host` | Address the unauthenticated GoBGP management API listens on. Takes effect only together with `gobgp.service.api.enabled=true`; otherwise the API listens on localhost inside the pod. See [GoBGP management API](#gobgp-management-api) | `127.0.0.1` |
| `gobgp.service.api.enabled` | Publish the API port on `serviceradar-gobgp` and apply the [shared ingress rules](#gobgp-management-api) when NetworkPolicy is enabled | `false` |
| `remoteAccess.desktop.rdp.webRTC.networkPolicy.enabled` | Render an additive core-only ICE egress policy; requires chart-wide NetworkPolicy and RDP | `false` |
| `remoteAccess.desktop.rdp.webRTC.networkPolicy.allowedCIDRs` | Explicit ICE destination IPv4/IPv6 CIDRs; DNS names and catch-all CIDRs are rejected | `[]` |
| `remoteAccess.desktop.rdp.webRTC.networkPolicy.allowedUDPPorts` | Explicit ICE UDP destination ports in `1..65535` | `[]` |
| `remoteAccess.desktop.rdp.webRTC.networkPolicy.allowedTCPPorts` | Explicit ICE TCP destination ports in `1..65535` | `[]` |
| `remoteAccess.desktop.rdp.webRTC.networkPolicy.*` | Alias of `webrtc.networkPolicy.*`; set only one of the two | |
| `webrtc.networkPolicy.enabled` | Render an additive core-only ICE egress policy (`serviceradar-webrtc-egress`); requires chart-wide NetworkPolicy | `false` |
| `webrtc.networkPolicy.allowedCIDRs` | Explicit ICE destination IPv4/IPv6 CIDRs; DNS names and catch-all CIDRs are rejected | `[]` |
| `webrtc.networkPolicy.allowedUDPPorts` | Explicit ICE UDP destination ports in `1..65535` | `[]` |
| `webrtc.networkPolicy.allowedTCPPorts` | Explicit ICE TCP destination ports in `1..65535` | `[]` |
| `webrtc.iceCredentials.backend` | WebRTC ICE credential backend: `none` (STUN only) or `static_secret` (per-viewer TURN REST credentials). See [WebRTC TURN Relay](../../docs/docs/webrtc-turn-relay.md) | `none` |
| `webrtc.iceCredentials.ttlSeconds` | Minted TURN credential lifetime, `60..3600` | `600` |
| `webrtc.iceCredentials.staticSecret.existingSecretName` / `.secretKey` | Operator-created Secret (and key) holding the TURN REST shared secret, mounted into web-ng and the TURN relay, and into core-elx when `peerTurnUrls` is set | `""` / `shared-secret` |
| `webrtc.iceCredentials.turnUrls` / `.peerTurnUrls` | Extra TURN URLs for browsers / for core-elx (servers outside this chart). URLs only. Peer URLs must be `turn:` with transport omitted or `transport=udp` | `[]` |
| `webrtc.turnServer.enabled` | Deploy the chart-managed TURN relay (image `serviceradar-turn-relay`); requires `backend: static_secret` and `externalHostname` | `false` |
| `webrtc.media.portRange.min` / `.max` | UDP ports core-elx binds for camera viewers and remote desktop sessions with `turnServer.enabled` | `20000` / `20499` |
| `webrtc.turnServer.exposure` | `gateway` (routes on `externalPorts`) or `service` (LoadBalancer only; other service types fail rendering). See [WebRTC TURN Relay](../../docs/docs/webrtc-turn-relay.md) | `gateway` |
| `webrtc.turnServer.tls.enabled` | Serve TURNS on 5349 with a certificate for `externalHostname` | `false` |
| `webrtc.turnServer.relayPortRange.min` / `.max` | In-cluster relay ports (never published), at least three per concurrent viewer, at most 1000 | `49160` / `50159` |
| `webrtc.turnServer.socketBuffers.receiveBytes` / `.sendBytes` | UDP socket buffers the relay asks for; the node caps them at `net.core.rmem_max` / `net.core.wmem_max`, which the chart does not change | `8388608` |
| `webrtc.turnServer.dnsCIDRs` | DNS servers outside `kube-system` the relay may query, such as a node-local cache | `[]` |
| `webrtc.turnServer.affinity` | Kubernetes affinity for the relay pod | `{}` |
| `cnpg.localDevAccess.enabled` | Render a CNPG primary ingress NetworkPolicy for local developer workstation access | `false` |
| `cnpg.localDevAccess.policyName` | Name for the local developer CNPG ingress NetworkPolicy | `cnpg-allow-local-dev-postgres` |
| `cnpg.localDevAccess.allowedCIDRs` | CIDRs allowed to connect directly to the CNPG primary on TCP/5432 | `[]` |
| `podDisruptionBudgets.enabled` | Render PDBs for core, web-ng, datasvc, and agent-gateway | `true` |
| `podDisruptionBudgets.minAvailable` | Minimum available pods for ServiceRadar PDBs | `1` |
| `global.storage.encryptedStorageClassName` | StorageClass used by durable database/object-store PVCs when no service-specific class is set | `encrypted` |
| `global.storage.allowInsecureStorage` | Allow durable PVCs to inherit the cluster default or use a known non-encrypted class. Lab/demo only. | `false` |
| `cnpg.storageClass` | StorageClass for CNPG database volumes. Defaults to `global.storage.encryptedStorageClassName` when empty. | `""` |
| `cnpg.backup.enabled` | Render CNPG native Barman object-store backup and scheduled base-backup resources | `false` |
| `cnpg.backup.barmanObjectStore.destinationPath` | Object-store destination path for CNPG WAL archives and base backups | `""` |
| `cnpg.backup.barmanObjectStore.s3Credentials.secretName` | Kubernetes Secret containing object-store access keys referenced by CNPG | `""` |
| `cnpg.backup.egressCIDRs` | IPv4 or IPv6 object-store ranges for WAL archiving and base backups. Leave empty if CNPG egress is unrestricted. With CNPG and backups enabled, the chart grants access only to this cluster's instance pods once it confirms existing restrictions (see `cnpg.backup.egressAlreadyRestricted`). The chart rejects catch-all ranges before rendering the Kubernetes policy. With `networkPolicy.calicoLogDenied.enabled`, the chart also adds a Calico allow before the final deny. | `[]` |
| `cnpg.backup.egressPort` | TCP destination port allowed for `cnpg.backup.egressCIDRs`. Match the object-store endpoint port. | `443` |
| `cnpg.backup.egressAlreadyRestricted` | Use an unquoted boolean. The chart assumes restricted egress only with `networkPolicy.enabled` and `networkPolicy.podSelectorMatchAll` in the release namespace. Otherwise, for enabled CNPG backups with ranges set, rendering fails if either chart policy is enabled and skips the rules if both are off. Set `true` only after verifying that a custom selector, separate namespace policy or external policy already restricts CNPG egress. This adds the backup rules even with both policies off. Without existing restrictions, the new policy blocks DNS, replication and Kubernetes API access. | `false` |
| `cnpg.backup.scheduledBackup.schedule` | Six-field CNPG ScheduledBackup cron expression | `"0 0 0 * * *"` |
| `nats.persistence.storageClassName` | StorageClass for NATS JetStream file-store volumes. Defaults to `global.storage.encryptedStorageClassName` when empty. | `""` |
| `nats.requireHybridClientKex` | [Hybrid TLS policy for the NATS client listener](../../docs/docs/tls-security.md#nats-cluster-routes-and-upstream-leaf-links) | [Chart defaults](values.yaml) |
| `nats.requireHybridRouteKex` | [Hybrid TLS policy for cluster routes](../../docs/docs/tls-security.md#nats-cluster-routes-and-upstream-leaf-links) | [Chart defaults](values.yaml) |
| `nats.leafnodes.requireHybridKex` | [Hybrid TLS policy for leaf links](../../docs/docs/tls-security.md#nats-cluster-routes-and-upstream-leaf-links) | [Chart defaults](values.yaml) |
| `datasvc.data.storageClassName` | StorageClass for optional datasvc local object-store volumes. Defaults to `global.storage.encryptedStorageClassName` when enabled and empty. | `""` |
| `webNg.checkOrigin` | Enable Phoenix/LiveView origin checks for browser and WebSocket requests. Disable only for local reverse-proxy debugging. | `"true"` |
| `cnpg.pooler.enabled` | Deploy a CNPG-managed PgBouncer pooler | `false` |
| `cnpg.pooler.instances` | PgBouncer pooler pod count | `3` |
| `cnpg.pooler.ha.podAntiAffinity.type` | Pooler pod spreading mode, `preferred` or `required` | `preferred` |
| `cnpg.pooler.monitoring.podMonitor.enabled` | Create a Prometheus Operator PodMonitor for PgBouncer metrics | `false` |
| `cnpg.pooler.route.core` | Route core runtime database traffic through the pooler when enabled | `true` |
| `cnpg.pooler.route.webNg` | Route web-ng runtime database traffic through the pooler when enabled | `true` |
| `observability.enabled` | Render the ServiceRadar Prometheus/Grafana observability bundle | `false` |
| `observability.prometheus.serviceMonitors.enabled` | Create Prometheus Operator ServiceMonitors for scrapeable ServiceRadar services | `true` |
| `observability.prometheus.serviceMonitors.targets.webNg.enabled` | Scrape web-ng `/metrics` through the `serviceradar-web-ng` service | `true` |
| `observability.prometheus.serviceMonitors.targets.core.enabled` | Scrape core-elx `/metrics` through the `serviceradar-core` service | `true` |
| `observability.prometheus.serviceMonitors.targets.agentGateway.enabled` | Scrape agent-gateway `/metrics` through the internal metrics service | `true` |
| `observability.prometheus.rules.enabled` | Create ServiceRadar PrometheusRule groups for scrape, database, and PgBouncer health | `true` |
| `observability.prometheus.rules.labels` | Extra labels for Prometheus rule discovery, for example `release: kube-prom` | `{}` |
| `observability.grafana.dashboards.enabled` | Create Grafana dashboard ConfigMaps for the ServiceRadar dashboard folder | `true` |
| `observability.grafana.dashboards.labels` | Grafana sidecar discovery labels for dashboard ConfigMaps | `grafana_dashboard: "1"` |
| `secrets.autoGenerate` | Auto-generate secrets | `true` |
| `serviceAccounts.<component>` | Neutral workload account override | `""` |
| `trustDomain` | Neutral workload trust domain | `""` |
| `cnpg.clusterName`, `cnpg.instances`, `cnpg.storageClass`, `cnpg.storageSize` | Neutral cluster overrides; null retains built-in defaults | `null` |
| `cnpg.namespace` | Cluster namespace; blank retains the release namespace | `null` |
| `webNg.adminEmail` | Bootstrap admin email | `root@localhost` |
| `webNg.adminPasswordForceSync` | Enable bootstrap secret rotation handling; see [Bootstrap Admin Access](../../docs/docs/auth-configuration.md#bootstrap-admin-access-self-hosted). | `false` |
| `webNg.auth.forceLocalLogin` | Break-glass switch that permits local password login regardless of SSO enforcement. Leave false for normal installs; use the per-user Local password login toggle instead. | `false` |
| `webNg.auth.disableSso` | Hide the SSO button on the sign-in page | `false` |
| `webNg.cameraRelay.webRTC.enabled` | Enable WebRTC playback for camera relay viewers (LiveView and dashboard camera API); viewers otherwise use the websocket transports | `false` |
| `webNg.cameraRelay.webRTC.iceServers` | Public STUN/TURN endpoints for camera relay viewers; each entry may contain only `urls` (credentials are rejected). Rendered only when WebRTC is enabled | `[]` |
| `webNg.clientIp.trustXForwardedFor` | Honor `x-forwarded-for` for client IP extraction (audit logs, rate limiting). Enable only when web-ng sits behind a trusted proxy, e.g. the shared envoy Gateway API. | `false` |
| `webNg.clientIp.trustedProxyCidrs` | CIDRs of trusted direct peers (envoy/gateway pod or service ranges) allowed to set `x-forwarded-for`. List only the proxy's own range: every CIDR here is an address web-ng will never report as a client, so RFC1918 wholesale makes LAN clients unreportable. Ignored when `trustXForwardedFor` is false. | `[]` |
| `agent.resources.limits.cpu` | Agent CPU limit | `500m` |
| `agent.checkersStorage.enabled` | Persist agent checker config under `/var/lib/serviceradar/checkers` | `true` |
| `agent.cacheStorage.enabled` | Persist agent runtime cache under `/var/lib/serviceradar/cache` | `true` |
| `agent.runtimeStorage.enabled` | Persist managed agent release runtime under `/var/lib/serviceradar/agent` | `true` |
| `nvr.enabled` | Render the `serviceradar-nvr` StatefulSet (runtime and health probes only; recording pools are not enrolled). Requires `nvr.storage.storageClassName` and one distinct `nvr.storage.storageIds` UUID per ordinal. See [NVR runtime and replicated storage](../../docs/nvr-runtime.md) | `false` |
| `nvr.ingest.enabled` | With `nvr.enabled`, mount the private mTLS ingest listener on each NVR replica (`nvr.ingest.port`, default `8443`) and the matching client credentials on `serviceradar-core`, and add a network-policy rule letting `serviceradar-core` reach that port. Requires distinct pre-provisioned Secrets: `nvr.ingest.configSecretName` (`config.json`), `tokenSecretName` (`ingest-token`), `tlsSecretName` (`tls.crt`, `tls.key`, `ca.crt`) and the same three under `nvr.ingest.client`; server and client TLS Secrets must differ. `nvr.ingest.client.cameraRecordingEnabled` additionally permits explicit one-shot capture and enables policy-driven [continuous recording](../../docs/nvr-ingest.md#continuous-recording) for cameras with `mode == :continuous`. See [Private NVR recording input](../../docs/nvr-ingest.md) | `false` |
| `nvr.read.enabled` | With `nvr.enabled`, mount the private mTLS playback read listener on each NVR replica (`nvr.read.port`, default `8444`, distinct from `8095` and `nvr.ingest.port`; `nvr.read.playbackReadSlots`, default `8`, 1 through 64) and the matching client credentials on `serviceradar-web-ng`, and add a network-policy rule letting only `serviceradar-web-ng` reach that port. Requires distinct pre-provisioned Secrets: `nvr.read.configSecretName` (`config.json`), `tokenSecretName` (`read-token`), `tlsSecretName` (`tls.crt`, `tls.key`, `ca.crt`) and the same three under `nvr.read.client`; server and client TLS Secrets must differ, read token Secrets must differ from ingest token Secrets, and `nvr.read.client.tlsSecretName` must differ from ingest TLS Secrets. See [Playback read listener](../../docs/nvr-ingest.md#playback-read-listener) | `false` |
| `nvr.archive.enabled` | With `nvr.ingest.enabled`, let Core ask an NVR replica to upload a sealed block to an S3-compatible bucket through Longshore and verify it by readback. Applies `nvr.archive.seccompProfile` (`RuntimeDefault` or `Localhost` with a relative `localhostProfile`; `Localhost` adds the node selector `serviceradar.io/media-storage-node-prepared: "true"`) and lets the NVR pods reach `nvr.archive.providerEgress.cidrs` (required, explicit CIDRs) on `providerEgress.port` (default `443`). No bucket credential is mounted: Core sends it with each request. See [Archive upload](../../docs/nvr-runtime.md#archive-upload) | `false` |
| `nvr.maxDurationMs` | Longest NVR recording session and ingest request, including its seal (`SERVICERADAR_NVR_MAX_DURATION_MS`, at most 300000). The default is the ceiling so a 270-second Core capture fits; the service's own default without the chart is 30000. See [Private NVR recording input](../../docs/nvr-ingest.md#bounded-relay-coordinator) | `300000` |
| `nvr.maxBlockFragments` | Fragments (about 2 s each) per local NVR block before rotation (`SERVICERADAR_NVR_MAX_BLOCK_FRAGMENTS`, 8 through 256; the chart refuses other values). Blocks also rotate at 16 MiB. 150 keeps one 270-second Core capture in one block, about 320 blocks per camera per day for a low-bitrate stream; blocks are not reclaimed yet. Lowering it affects new blocks only. See [NVR runtime and replicated storage](../../docs/nvr-runtime.md) | `150` |
| `webNg.gatewayAddress` | External gateway address for edge agents (`host:port`). Set this explicitly when the agent gateway is exposed on a different host than the web endpoint. Otherwise the chart derives port `50052` from `webNg.host`, `ingress.host`, or `gatewayApi.host` (in that order), then falls back to the in-cluster service name. | `""` |

### Storage Encryption

Remote-access recordings currently persist as CNPG rows. The planned object-store path uses the NATS/datasvc durable storage path. Production installs therefore fail closed by default to an encrypted storage class:

```yaml
global:
  storage:
    encryptedStorageClassName: encrypted
    allowInsecureStorage: false
```

Set `cnpg.storageClass`, `nats.persistence.storageClassName`, or `datasvc.data.storageClassName` when a cluster uses service-specific encrypted classes. Local/demo clusters without encrypted CSI support must opt in explicitly:

```yaml
global:
  storage:
    allowInsecureStorage: true
```

Do not use the insecure override for production remote-access deployments.

### ServiceRadar Observability Bundle

The `observability` values tree provisions Prometheus Operator resources and Grafana dashboards for Kubernetes installs. It intentionally renders scrape targets only for endpoints that are known to expose Prometheus format. At the moment this includes web-ng `/metrics`, core-elx `/metrics`, agent-gateway `/metrics`, CNPG PodMonitor metrics, and the CNPG PgBouncer Pooler PodMonitor when the pooler is enabled.

The bundled Grafana dashboards are stored under `helm/serviceradar/dashboards/` and are published as ConfigMaps with configurable sidecar labels. kube-prometheus-stack defaults work with:

```yaml
observability:
  enabled: true
  prometheus:
    rules:
      labels:
        release: kube-prom
  grafana:
    dashboards:
      labels:
        grafana_dashboard: "1"
```

Initial scrape inventory:

| Component | Prometheus coverage | Notes |
|-----------|---------------------|-------|
| web-ng | `ServiceMonitor/serviceradar-web-ng` | Scrapes `/metrics` on the internal metrics port. Auth and the public-port fallback are in [Prometheus Metrics Scraping and Authentication](../../docs/docs/helm-configuration.md#prometheus-metrics-scraping-and-authentication). |
| core-elx | `ServiceMonitor/serviceradar-core` | Scrapes `/metrics` on the core service port `9090`. |
| agent-gateway | `ServiceMonitor/serviceradar-agent-gateway` | Scrapes `/metrics` through the internal `serviceradar-agent-gateway-metrics` ClusterIP service. |
| CNPG | CNPG-managed `PodMonitor` | Enabled through the CNPG cluster monitoring flag. |
| PgBouncer | `cnpg.pooler.monitoring.podMonitor.enabled` | Scrapes CloudNativePG Pooler metrics on port `metrics`. |
| flow-collector | Optional `ServiceMonitor` | Rendered only when `flowCollector.service.ports.metrics.enabled=true`. Disabled in demo until the metrics listener is enabled. |
| NATS | Not scraped by default | NATS exposes JSON monitoring on 8222; add a NATS Prometheus exporter before scraping it as Prometheus metrics. |
| log-collector, trapd, BMP collector, datasvc, agent | Not scraped by default | No confirmed Prometheus metrics endpoint is exposed by the chart today. Add exporters before enabling scrape targets. |

### HA And JetStream Sizing

The base chart defaults the core control plane, shared ingest workers, datasvc,
and NATS to three replicas. The `demo` overlay
(`helm/serviceradar/values-demo.yaml` in the ServiceRadar repository; it is not
shipped in the published chart) repeats that validated topology and adds
demo-specific external ingest settings. Core connects to the NATS service
in the release namespace using TLS and its chart-managed credentials. It
uses this connection for control-plane subscriptions and JetStream
provisioning. The Rust telemetry writer uses its own NATS identity for
ingestion.

The demo overlay sets the following replica counts.

- `core.replicas=3`
- `webNg.replicas=3`
- `agentGateway.replicas=3`
- `datasvc.replicaCount=3`
- `logCollector.replicaCount=3`
- `trapd.replicaCount=3`
- `flowCollector.replicaCount=1` (single pod + Recreate + RWO marker PVC; JetStream HA is `config.stream_replicas=3`)
- `bmpCollector.replicaCount=3` (demo only; `values-ha.yaml` does not enable or scale BMP)

Setting `core.replicas=0` renders zero replicas for an operator-requested drain.
If the key is absent from the merged values, the template falls back to one;
omitting an override still uses the chart default shown above. Desired zero does
not prove that running owners have retired. Persistent-spool controller conversion
remains unimplemented; its required guard and retirement checks are specified in
the [conversion protocol](../../openspec/changes/add-persistent-camera-spool/conversion-protocol.md).

The control-plane and ingest workers above rely on shared JetStream durable consumers or shared streams. The important knobs are:

| Parameter | Purpose | Default |
|-----------|---------|---------|
| `nats.jetstream.profile` | JetStream sizing profile (`compact`, `small`, `medium`, `large`, `tenant-2g`) supplying `max_file_store` and every stream size below; the chart fails at render time when the reservations exceed 85% of `max_file_store` or `max_file_store` exceeds 94% of `nats.persistence.size`. See [JetStream sizing values](../../docs/docs/helm-configuration.md) and `docs/nats-jetstream-profile-runbook.md` | `small` |
| `datasvc.jetstreamReplicas` | Replica count for KV/object streams owned by datasvc | `3` |
| `datasvc.bucketMaxBytes` | Max bytes for `KV_serviceradar-datasvc` | unset (`nats.jetstream.profile` supplies it; 1 GiB in `small`) |
| `datasvc.objectMaxBytes` | Max bytes for a single object upload | `536870912` |
| `datasvc.objectStoreBytes` | Max bytes exposed to datasvc object-store config | unset (profile supplies it; 4 GiB in `small`) |
| `bumblebeeCatalogRefresh.enabled` | Runs the daily Bumblebee exposure-catalog refresh on core (first run at boot); off means agents never receive a scannable catalog | `true` |
| `objectStoreRetention.enabled` | Enables scheduled cleanup for ServiceRadar-owned object-store namespaces | `true` |
| `objectStoreRetention.dryRun` | Logs retention decisions without deleting eligible objects | `false` |
| `objectStoreRetention.agentReleaseKeepLatest` | Imported agent releases to retain when not protected by rollout state | `1` |
| `objectStoreRetention.nativeAddonOrphanGraceSeconds` | Grace period before deleting unreferenced native add-on objects | `604800` |
| `webNg.nativeAddonImport.autoSyncEnabled` | Sync the primary and [additional trusted catalogs](../../docs/docs/native-addons.md#additional-trusted-catalogs) so tracking profiles can see newer packages | `true` |
| `webNg.nativeAddonImport.syncIntervalSeconds` | Seconds between add-on catalog syncs | `3600` |
| `webNg.nativeAddonImport.autoApproveAddonIds` | Add-on ids whose imports are approved automatically; approval is the security boundary, so this is empty by default. It does not cover device access: a build declaring a device the add-on's newest other approved package did not stays pending explicit approval | `[]` |
| `webNg.firstPartyPluginImport.autoApproveWithinGrant` | Approve a verified first-party Wasm plugin package automatically (audited) when it requests nothing beyond its plugin's latest approved grant; first versions, widened grants and non-first-party packages stay staged | `true` |
| `core.wasmPluginAutomaticRollouts` | Roll Wasm plugin owners that track the latest approved version (manual assignments and target policies) forward to a newly approved stable version through a health-gated rollout; `false` leaves them until an operator starts one | `true` |
| `logCollector.rfc3164Timezone` | Assumed IANA time zone for RFC3164 messages without a zone, shared by UDP and TCP collectors | `UTC` |
| `logCollector.streamReplicas` | Replica count for the shared `events` stream | `3` |
| `logCollector.streamMaxBytes` | Max bytes for the shared `events` stream | unset (profile supplies it; 2 GiB in `small`) |
| `bmpCollector.config.streamReplicas` | Replica count for the dedicated `ARANCINI_CAUSAL` stream | `1` |
| `bmpCollector.config.streamMaxBytes` | Max bytes for the dedicated BMP stream | unset (profile supplies it; 2 GiB in `small`) |

Dedicated **`flows`** stream (flow-collector owns ensure/reconcile; not the shared `events` bus):

| Parameter | Purpose | Default |
|-----------|---------|---------|
| `flowCollector.config.stream_name` | JetStream stream name for raw flows | `flows` |
| `flowCollector.config.stream_replicas` | JetStream replica count for the dedicated `flows` stream | `3` |
| `flowCollector.config.stream_max_bytes` | Max bytes for the dedicated `flows` stream | unset (profile supplies it; 8 GiB in `small`) |
| `flowCollector.config.stream_max_age_secs` | Max age for the dedicated `flows` stream | `21600` (6h) |

In `demo`, the shared `events` path runs at `3` replicas with smaller reserved caps so JetStream placement fits within the account budget. Datasvc keeps the KV stream small while leaving object-store headroom for one retained agent release plus a replacement import before retention runs. `bmpCollector` runs with `3` pods in demo, but its dedicated stream is still intentionally left at `1` replica until that stream budget is sized separately.

### Rolling Back Across the Flows Cutover

A plain `helm rollback` is unsafe when the target revision still configures the
flow collector with `stream_name: events`: Helm restores the old image before
that image can detach subjects from the dedicated `flows` stream. From a source
checkout, use the guarded helper so the current image transfers ownership back
before Helm starts the old image:

```bash
scripts/prepare-flow-collector-rollback.sh \
  --release serviceradar \
  --namespace <namespace> \
  --revision <legacy-revision>
```

For GitOps, pause reconciliation and use `--prepare-only --target-config` with
the target revision's rendered `flow-collector.json`; this mode does not require
Helm release history. Select the old revision immediately after preparation
succeeds. See the
[NetFlow ingest guide](../../docs/docs/netflow.md#downgrading-across-the-stream-ownership-cutover)
for the failure mode and recovery instructions.

### Notes

- Ingress is disabled by default; set `ingress.enabled=true` and provide `ingress.host` (plus TLS settings if needed).
- A pre-install hook auto-generates `serviceradar-secrets` (JWT/API key, admin password + bcrypt hash) unless you disable it with `--set secrets.autoGenerate=false`. If you disable it, create the secret yourself at `secrets.existingSecretName` (default `serviceradar-secrets`).
- That shared secret also owns the default edge onboarding signing key and Erlang cluster cookie. Leave `secrets.edgeOnboardingKey` and `webNg.clusterCookie` empty to auto-generate unique install-scoped values; set them explicitly only when you need deterministic secret material or are rotating to a planned replacement.
- If `secrets.autoGenerate=false`, your pre-created secret must also include `edge-onboarding-key`, `cluster-cookie`, `web-ng-secret-key-base`, and the other runtime keys expected by the chart.
- For runtime certificate and NATS signing key provisioning on install and upgrade, see the [in-chart certificate generator](../../docs/docs/tls-security.md#in-chart-certificate-generator).
- The chart does not generate image pull secrets. Published images pull anonymously, so `image.registryPullSecret` defaults to empty; set it to a secret you create when pulling through an authenticated mirror. Keep a real secret name there if you enable `argocdImageUpdater.pullSecretReader`, whose Role needs one.
- The in-cluster agent writes mutable checker config, cache files, and managed release payloads under `/var/lib/serviceradar`; keep the default PVC-backed `agent.*Storage` settings enabled in Kubernetes production environments.

### Mirroring third-party images

Use `image.thirdParty.<name>.repository` for `nats`, `alpine`, `busybox`, `mysql`,
and `kubectl`. NATS continues to use `image.tags.nats` for its tag. The other
images in this list use `image.thirdParty.<name>.tag`. For a mirror that carries the same tags as
upstream, override only the repositories so chart upgrades continue to select
the tags. Docker Hub proxies typically use `library/` for official images,
for example `<mirror>/dockerhub/library/nats`.

When upgrading with `helm upgrade --reuse-values` from a chart that predates
`image.thirdParty`, missing settings use the chart's fallback image references.
Explicit overrides, including `image.tags.nats`, still apply. See
[`values.yaml`](values.yaml) for the default image tags.

Quote version tags in values files, for example `tag: "3.20"`. YAML parses an
unquoted `3.20` as `3.2`, which the chart rejects.

Dgraph and GoBGP use `dgraph.image` and `gobgp.image` respectively. Set the separate image overrides for
any of these optional workloads you enable:

- Dgraph backup CronJobs use `dgraph.backups.image`.
- The Dgraph Alpha init container uses `dgraph.alpha.initContainers.init.image`.
- Ratel uses `dgraph.ratel.image`.
- The faker GoBGP init container uses `faker.gobgp.image`.

For authenticated mirrors, set `image.registryPullSecret` as described above
for ServiceRadar chart pods. For Dgraph pods, including the backup CronJobs,
set `global.imagePullSecrets` to a non-empty list of secret names or
`{name: ...}` entries. If that list is empty or unset, Dgraph uses
`dgraph.image.pullSecrets`, a list of secret names.

### Restrict service logins to the application database

On a shared Helm-managed CNPG cluster, other databases may allow connections
through PUBLIC. Set `cnpg.databaseRestrictedGroup` to limit ordinary network
connections by members of one dedicated group to `cnpg.database`. The chart
uses the default authentication rules when the effective group is unset or
empty. The [demo overlay](values-demo.yaml) enables the restriction, so
omitting the key from a later values file keeps it enabled.
Both names must match `^[A-Za-z_][A-Za-z0-9_-]{0,62}$` when enabled.

```yaml
cnpg:
  database: example_app
  databaseRestrictedGroup: example_services
```

1. Use the existing application database name. Create an empty NOLOGIN group
   without object grants. The database administrator owns the group, logins
   and privileges. The chart manages only the connection rules.
2. Apply the setting. After reconciliation, check `pg_hba_file_rules` on the
   primary and each replica for errors and earlier matching rules. The
   group-specific TLS rule must require SCRAM and the configured client
   certificate policy. The group rejection must precede general TLS access.
3. Test with a disposable member using fresh connections and verified TLS.
   Confirm success on the application database and refusal on a second
   database with PUBLIC CONNECT. Check that an authorized nonmember still
   connects. Repeat for each available route, including poolers. A proxy
   that substitutes a shared backend identity needs its own restriction.
   Keep unverified routes closed. Local sockets and privileged operator
   identities are outside this policy.
4. Provision logins with membership before enabling them. Keep membership
   during rotation and drain existing sessions when changing scope.
   PostgreSQL checks these rules only when a connection starts.
5. Removing membership, renaming the group or rolling back the setting can
   widen access. First disable every affected login, including indirect
   members, and drain sessions. Remove those logins or verify equivalent
   restrictions before allowing connections again.

### CNPG telemetry retention

Installs that keep telemetry in CNPG set retention under `core.observabilityRetention`. `DataRetentionWorker` reconciles the Timescale policies on its nightly run. When StarRocks is enabled it remains the telemetry store, and `analytics.starrocks.retentionDays` is unchanged by these keys.

`defaultDays` is optional. Leave it unset and each dataset keeps its own window. Set it to cap raw CNPG telemetry at that many days. A per-dataset value may be shorter. The ceiling takes effect on the next `DataRetentionWorker` run. Migrations install the per-dataset values until that run. Capacity forecasts stay on `capacityForecastsDays`. Hourly rollups never go below 7 days, because their refresh window is 5 days. Chunk intervals must stay smaller than the applied retention. Continuous-aggregate refresh windows stay strictly inside the source retention.

Raw `timeseries_metrics` is the largest CNPG telemetry table, and it is only small once compressed. `timeseriesMetricsChunkIntervalHours` sets the size of new chunks and `timeseriesMetricsCompressAfterHours` sets how long a closed chunk waits before the hourly compression job takes it. The worker also turns compression on when the table has none. A database bootstrapped from a schema baseline older than the one that carries TimescaleDB compression settings and policy jobs starts that way; a new install already has compression and the worker leaves it unchanged. The job then compresses the existing backlog one chunk at a time. Each chunk needs free space for its compressed copy and the sort's temporary files, so on a nearly full volume grow the PVC before that run.

Flow records (NetFlow, sFlow, IPFIX, and process attribution) are stored only in StarRocks. Migration `20261019160000` dropped `platform.ocsf_network_activity`, so `ocsfNetworkActivityDays` and `ocsfNetworkActivityChunkIntervalHours` no longer govern a live CNPG hypertable and `defaultDays` does not apply to them. They remain for the older migration that still reads them.

The migration-only tables (`adhocScanResultsDays`, `serviceStatusDays`, `endpointInventoryHistoryDays`) and rollup aggregates (`spansRedDays`, `tracesStatsDays`, `otelMetricsHourlyStatsDays`) are reconciled retention-only: their chunk intervals and compression stay as migrations installed them. Before a shorter retention applies, the worker clamps the refresh `start_offset` of `endpoint_inventory_package_counts_hourly`, `endpoint_inventory_cpe_counts_hourly`, `services_availability_5m`, and `otel_metrics_hourly_stats` strictly inside it, and floors each aggregate's own retention at that clamped window. `endpointInventoryHistoryDays` and `tracesStatsDays` are not capped by `defaultDays`. `tracesStatsDays` is the explicit value, or 14 days when omitted, floored at the clamped refresh window. The worker sets `traces_stats_5m` to that target whatever window is installed. A later run leaves an installed value that already equals it, including 14 days and shorter.

| Parameter | Description | Default |
|-----------|-------------|---------|
| `core.observabilityRetention.defaultDays` | Optional ceiling, in days, for raw CNPG telemetry. Omit it to leave each dataset on its own window | unset |
| `core.observabilityRetention.traceSummaryDays` | Trace summary row retention | `3` |
| `core.observabilityRetention.otelTracesDays` | Raw span retention | `3` |
| `core.observabilityRetention.logsDays` | Log retention | `30` |
| `core.observabilityRetention.otelMetricsDays` | OTel metrics retention | `30` |
| `core.observabilityRetention.otelMetricPointsDays` | OTel metric point retention | `30` |
| `core.observabilityRetention.ocsfEventsDays` | OCSF event retention | `14` |
| `core.observabilityRetention.ocsfNetworkActivityDays` | Read only by an older migration. The CNPG network activity table no longer exists | `90` |
| `core.observabilityRetention.rawMetricsDays` | Raw host metric retention (`cpu`, `memory`, `disk`, `process`) | `7` |
| `core.observabilityRetention.timeseriesMetricsDays` | Raw `timeseries_metrics` retention | `7` |
| `core.observabilityRetention.timeseriesMetricsChunkIntervalHours` | Chunk interval for new raw `timeseries_metrics` chunks | `4` |
| `core.observabilityRetention.timeseriesMetricsCompressAfterHours` | Hours a closed raw `timeseries_metrics` chunk stays uncompressed | `2` |
| `core.observabilityRetention.capacityForecastsDays` | Capacity forecast retention. Not capped by `defaultDays` | `395` |
| `core.observabilityRetention.hourlyRollupDays` | Hourly rollup retention. Floored at 7 days | `395` |
| `core.observabilityRetention.adhocScanResultsDays` | Ad-hoc scan result retention | `30` |
| `core.observabilityRetention.serviceStatusDays` | `service_status` and `events` retention | `14` |
| `core.observabilityRetention.endpointInventoryHistoryDays` | Endpoint inventory scan/package history retention. Not capped by `defaultDays` | `395` |
| `core.observabilityRetention.spansRedDays` | `spans_red_1h` aggregate retention | `90` |
| `core.observabilityRetention.otelMetricsHourlyStatsDays` | `otel_metrics_hourly_stats` aggregate retention | `90` |
| `core.observabilityRetention.tracesStatsDays` | `traces_stats_5m` aggregate retention. Not capped by `defaultDays`. Omit for the 14-day migration window | unset |
| `core.observabilityRetention.otelTracesChunkIntervalHours` | Chunk interval for new trace chunks | `6` |
| `core.observabilityRetention.logsChunkIntervalHours` | Chunk interval for new log chunks | `24` |
| `core.observabilityRetention.otelMetricsChunkIntervalHours` | Chunk interval for new OTel metric chunks | `24` |
| `core.observabilityRetention.otelMetricPointsChunkIntervalHours` | Chunk interval for new OTel metric point chunks | `6` |
| `core.observabilityRetention.ocsfEventsChunkIntervalHours` | Chunk interval for new OCSF event chunks | `6` |
| `core.observabilityRetention.ocsfNetworkActivityChunkIntervalHours` | Read only by an older migration. The CNPG network activity table no longer exists | `24` |
| `core.observabilityRetention.rawMetricsChunkIntervalHours` | Chunk interval for new raw host-metric chunks | `24` |
| `core.observabilityRetention.capacityForecastsChunkIntervalHours` | Chunk interval for new capacity forecast chunks | `24` |

### MTR Automation Rollout

Automated MTR is **on by default** on core-elx:

```yaml
core:
  mtrAutomation:
    enabled: true
    baselineEnabled: true
    triggerEnabled: true
    consensusEnabled: true
    baselineTickMs: 60000
    consensusCohortRetentionMs: 300000
```

`enabled` is not a master switch. It is the value the three stage flags fall
back to when they are unset, and each stage's own flag is what starts its
worker. Because this chart renders all four, the block above is what a fresh
install runs and narrowing the rollout means setting the stage flags:

1. Baseline only (no trigger capture, no consensus):
```yaml
core:
  mtrAutomation:
    enabled: true
    baselineEnabled: true
    triggerEnabled: false
    consensusEnabled: false
    baselineTickMs: 60000
    consensusCohortRetentionMs: 300000
```
2. Baseline plus trigger capture (no consensus):
```yaml
core:
  mtrAutomation:
    enabled: true
    baselineEnabled: true
    triggerEnabled: true
    consensusEnabled: false
    baselineTickMs: 60000
    consensusCohortRetentionMs: 300000
```
3. Everything off:
```yaml
core:
  mtrAutomation:
    enabled: false
    baselineEnabled: false
    triggerEnabled: false
    consensusEnabled: false
    baselineTickMs: 60000
    consensusCohortRetentionMs: 300000
```

### Durable edge-record pipeline

The durable edge-record pipeline is always on. The
chart fails to render when any `edgeRecords` key is set; delete the block from
your values before upgrading (see "Upgrading from the static registry" in
`docs/docs/data-pipeline.md`).

Set `agent.edgeRecordSender.pollInterval` to a Go duration such as `10s` to
change how often the bundled agent forwards queued records. The agent defaults
to 30 seconds. Use Telemetry Writer settings to set the in-flight message
budget for ordered sources, batch sizes and concurrency.

- **Core** derives its contract registry from the release's contract catalog
  and signs each registry epoch with its edge issuer key. It issues a standing
  grant for a catalog contract when the contract is in the signed active
  epoch, the core node's release catalog holds its exact bundle, and the
  agent's partition has a row. It leases sweeps to every agent whose partition
  resolves and whose Hello advertises sweep lease plan checks. There is no
  leasing switch.
- **The gateway** installs the signed epochs from core's trust document,
  verifies each signature, and admits a record only against the exact epoch it
  names. It always runs the edge-record publisher, so it always connects to
  NATS, and its NATS identity may always publish the primary, audit and
  security-quarantine edge-record routes, in the broker's static users and in
  core's authorization callout grants alike.
- **The agent** always runs its edge-record sender and spool. Each producer
  emits edge records exactly while it holds core's grant for its contract and
  holds its data otherwise; the gateway refuses durable data on the status
  RPCs. Core sends the spool byte budget in the
  agent config. The bundled agent's config names only the spool directory,
  `<agent.runtimeStorage.basePath>/edge-records`, so the spool stays on the
  agent runtime volume. Keep `agent.runtimeStorage.enabled` on: with it off,
  the spool sits on an `emptyDir` and unsent records are lost when the pod is
  replaced.

**Issuer key.** Core stores its issuer key in CNPG, encrypted with the cloak
key. The first boot that finds no stored key imports the `edge-issuer-seed` of
the secrets Secret, which the secret generator creates once and preserves on
upgrade. For this release core mounts that seed and sets
`SERVICERADAR_EDGE_ISSUER_KEY_FILE` whenever the chart's secret generator
manages the Secret, so an installation that signed with the file key keeps it.
From then on the stored key wins, and changing the Secret value does not rotate
it. A mounted seed that is not a private, well-formed seed stops core from
storing a key; core never generates a replacement for it. With
`secrets.autoGenerate=false` the chart does not mount the seed and core
generates its own key. The release after this one removes the mount and the
Secret key.

Flow-attribution windows and OTLP relay frames use the same spool while the
agent holds a current `serviceradar.netprobe.flow_attribution` version 1 or
`serviceradar.otlp.relay` version 1 grant. Results of sweep groups the agent
runs from its own config, without a lease, move to edge records only when the
agent also holds a `serviceradar.sweep.unleased_results` version 1 grant; each
results response and its metric batch then take the edge path together, and
otherwise the agent holds both. Full traces from agent-scheduled MTR checks
travel as edge records only when the agent also holds a
`serviceradar.mtr.scheduled_trace` version 1 grant; the metrics grant does not
carry them. The gateway rejects records for any contract the signed epoch they
name does not carry.

Leased sweeps use complete terminal ICMP/TCP host windows. Partial-mode and MTR
windows are not supported by this projection yet. A stale-fence record that
carries a valid delivery grant is published on the audit route; see
`docs/edge-record-quarantine-runbook.md`. The sender persists terminal
resolutions and reclaims a fully drained segment when durable dispositions
cover every retained sequence. Permanently rejected records are copied into a
bounded local quarantine in the lane directory before that reclaim; the
policy, including eviction when the quarantine is full, is the interim local
quarantine in `openspec/changes/unify-sweep-results-proto/design.md`.
Retryable and unspecified dispositions, and unresolved records, stay on the
segment. Partial-tail compaction is not implemented. Reaching the spool budget
stops further appends. Quarantine occupancy, permanent rejections and
quarantine drops are counted on the agent's `/metrics` endpoint beside the
unresolved-byte and age gauges. An interrupted run remains incomplete and is
not rescanned once a record from that run has been admitted. A first append
the spool refuses for admission writes nothing and leaves the slot runnable,
so the executor can try the slot again. Any other first-append failure keeps
the slot consumed.

**Upgrade order.** Upgrade core and every agent-gateway replica first, confirm
each replica is ready on the new version, and only then upgrade the agents.
The agent compresses each sweep or sysmon metrics payload as one Zstandard
level 1 frame by default, and older core releases refuse compressed records at
ingest; agents and gateways do not negotiate a codec yet. Do not downgrade an
agent that has reclaimed its spool: reclamation turns `lane.seg` into a
symlink to a data directory, and older agent binaries refuse to open that
layout, which stops backlog delivery. Rolling back across the release that
made the pipeline always on is unsupported.

A successful deployment is proved by fresh scheduled executions, committed
edge-record ledger entries and normal host results from the same execution
after the rollout, followed by a check that the agent's spool stays within its
budget. Pod readiness alone does not prove this path.

### Hosted control plane credentials

`webNg.controlPlaneRuntime` installs the tokens a hosted control plane uses on
web-ng's private control-plane port. Self-hosted installs leave it off.

- `media` delivers recording storage: the destination, its keys, and which
  destination is active.
- `entitlements` applies the storage plan (space and retention). The plan is
  never a chart value.
- `mediaWorker` provides the [Vantage read-grant hook](#serviceradar-vantage-addon-hooks).
- `integrity.enabled` is off by default. Enable it independently to authorize
  the Integrity connector only for `POST /v1/media/workers/read-grants`.
  Point `integrity.existingSecret` and `integrity.secretKey` at a token of
  32 to 512 bytes. Send it as a bearer token in
  `x-serviceradar-control-plane-authorization`, with the deployment UUID in
  `x-serviceradar-deployment-ref` and the generation in
  `x-serviceradar-integrity-generation`. Web-ng rejects requests that also
  carry a generation header for another purpose.
  With `networkPolicy.enabled`, use `integrity.ingress.podSelector` and
  `integrity.ingress.namespaceSelector` together to admit connector pods
  from another namespace. See [values.yaml](values.yaml) for selector defaults.

These four purposes share one `deploymentRef`. Each needs its own `generation`
to raise on rotation. Use distinct Secret keys and token values across all
four purposes and the runtime credential. Helm checks Secret references,
and web-ng checks token values.

### ServiceRadar Vantage addon hooks

Camera AI features (semantic clip search, detections, event clips and their
overlays) come from the commercial ServiceRadar Vantage addon, which ships its
own chart and services. Without it, those features stay hidden or report that
they are unavailable. This chart only provides the hooks the addon uses:

- `vantage.enabled` turns on the `serviceradar-vantage` and
  `serviceradar-media-worker` NATS identities, issues the addon media worker's
  client certificate (`media-worker.pem`, CN `serviceradar-media-worker`) into
  the runtime certificate Secret, counts the addon's fixed `CAMERA_MEDIA_JOBS`
  (512Mi) and `CAMERA_MEDIA_RESULTS` (2Gi) streams in the JetStream budget, and
  leaves the addon media worker pods out of the namespace-wide egress policies
  (the addon supplies their policy). Core and web-ng hold no camera media
  subject grants.
- `webNg.controlPlaneRuntime.mediaWorker` enables web-ng's scoped read-grant
  endpoint (`POST /v1/media/workers/read-grants`) on the private
  control-plane port, with its own token Secret, `deploymentRef` and
  `generation`. With `vantage.enabled` and `networkPolicy.enabled`, the chart
  admits pods labelled `app: serviceradar-media-worker` to that port.
- `vantage.mediaWorker.allowNvrRead` and `nvrReadPort` (default 8445) admit
  pods labelled `app: serviceradar-media-worker` to the NVR analysis-read
  listener (`nvr.analysisRead`) for reads of recordings not yet archived.
- `SERVICERADAR_VANTAGE_RPC_ENABLED` on web-ng sends search and overlay
  requests to the addon over `vantage.rpc.*`.

## Network Requirements

### In-Cluster

| Source | Destination | Port | Protocol | Purpose |
|--------|-------------|------|----------|---------|
| Ingress | Web-NG | 4000 | TCP | User interface |
| Web-NG | Core | 8090 | TCP | API calls |
| Gateway | Core | 50052 | gRPC | Status reporting |
| Agent | Gateway | 50052 | gRPC | Service check results |

### Edge (External Agents)

| Source | Destination | Port | Protocol | Purpose |
|--------|-------------|------|----------|---------|
| Edge Agent | Gateway | 50052 | gRPC+mTLS | Service check results |

**Firewall Requirements:**
- Only port 50052 (gRPC) needs to be accessible from edge networks
- ERTS distribution ports (4369, 9100-9155) are not part of the ordinary ingress allowlist. When `networkPolicy.enabled=true`, they are allowed only from pods matching `networkPolicy.ingress.erts.podSelector` in the release namespace. Rotate `cluster-cookie` when changing cluster membership trust boundaries.
- Edge agents do not need database or internal API access

### GoBGP management API

`gobgp.api.port` (default `50051`) must differ from `gobgp.bgp.listenPort` (default `179`) even when the Service does not publish the API.

The gRPC management API has no authentication. By default, only clients inside the GoBGP pod
can use it, including the `gobgp` CLI via `kubectl exec`. The chart omits the `serviceradar-gobgp`
Service unless `gobgp.service.api.enabled` or `gobgp.service.bgp.enabled` is true.

Upgrading recreates the GoBGP pod once and briefly interrupts BGP sessions. Both health probes
now run `gobgp global` against the API inside the pod and require a response within five seconds.
Even if `helm upgrade --reuse-values` retains a wildcard host, the chart forces the listener to
`127.0.0.1` and omits the Service's gRPC port until you enable API publication.

For remote access, enable `networkPolicy.enabled` first (default `false`) and review the sources
below. Then set `gobgp.service.api.enabled=true` to publish the port and set `gobgp.api.host` to
a reachable address such as `0.0.0.0`. Without the policy, any pod that can reach that listener
can change routes.

With NetworkPolicy enabled and API publication disabled, the chart splits shared ingress into
two policies. `<fullname>-ingress-gobgp` excludes the API port from ordinary and ERTS ingress
to GoBGP. `<fullname>-ingress-except-gobgp` preserves the original rules for all other selected
pods, including the agent, which also uses TCP 50051.

When the effective shared port list is empty, the shared rules admit every port and protocol. The TCP
log collector, when enabled, appends its syslog port to `networkPolicy.ingress.allowedPorts`, so
`allowedPorts: []` then yields a syslog-only grant rather than an empty list. With an empty effective
list and no opt-in, the GoBGP pod is admitted only on TCP (except the API port), UDP and SCTP, so a
protocol outside those three (for example ICMP, on a CNI that enforces it) no longer reaches that one
pod through the shared rules. Every other pod keeps the unrestricted rules.

CNI plugins that ignore `endPort` admit only the first port of each range. Splitting a range
around the API port can therefore admit the next higher port on the GoBGP pod. The separate
`networkPolicy.ingress.gobgpExternal` rule uses a single BGP port and is unaffected.

With API publication enabled, the shared policy applies unchanged. When the effective port list
allows `gobgp.api.port` (as it does for 50051 by default), every source allowed by
`networkPolicy.ingress.allowSameNamespace` (on by default), `allowedNamespaces` and `allowedCIDRs`
can reach the remote listener. ERTS sources also have access if their configured ports include
the API port. The chart has no separate source list for the API. Trust each allowed source
to change routes before enabling remote access.

### RFC3164 sender time zones

Set `logCollector.rfc3164Timezone` to an IANA zone such as `America/New_York`
when syslog senders omit their time zone. Docker Compose uses the equivalent
`input.rfc3164_timezone` setting in `docker/compose/flowgger.docker.toml`.
Both default to UTC. Messages with an explicit zone retain that zone.

The collector applies the configured zone's daylight saving rules to both
RFC3164 and ClearPass standard timestamps. It preserves ClearPass milliseconds.
When clocks move back, a repeated local time means the first occurrence.
When clocks move forward, `auto` mode keeps the entire raw line and uses
the receive time if the timestamp falls in the skipped interval.

A syslog record is stored under the sender's timestamp, with the receive time
as its observed timestamp. When the sender's clock looks wrong, the record is
stored under the receive time instead: an RFC3164 timestamp more than one hour
from the receive time in either direction (this also applies to delayed RFC3164
messages), or a zoned timestamp (RFC5424 and other formats with a zone) more
than 24 hours ahead of it or more than 30 days behind it. The comparison uses
whole seconds. The parsed timestamp is retained as
`_syslog_original_timestamp` in log attributes, with
`_syslog_timestamp_fallback=true`. The collector applies these limits before publication. Existing stored rows are not rewritten.

### Unified syslog collector

`logCollector` runs UDP syslog, optional TCP syslog, and OTLP in one Deployment.
`logCollector.tcpCollector.enabled` controls the TCP listener; `listen`, `format`
and `framing` configure its `[[inputs]]` entry in the shared Flowgger config.

For a custom TCP listen port, set the same numeric port in
`logCollector.tcpCollector.service.ports.syslog.targetPort`. Both internal
Service names then route to that listener. Set any enabled external TCP
Service's `targetPort` to the same port as well.

Both syslog transports publish OTLP batches to `logs.normalized.syslog` on
`events`. A different `tcpCollector.subject` fails rendering. The collector
uses its own client certificate for publishing and for the Zen rule bucket.
The first messages use the built-in mapping until rules arrive.

Use `logCollector.replicaCount` and `logCollector.resources` for the unified
workload. The legacy TCP-specific replica count, resources and stream replicas
are ignored. The `serviceradar-log-collector-tcp` Service remains an alias that
selects only pods labeled as TCP listeners, preserving the previous DNS name.
Its separate Deployment and ConfigMap are removed. Keep existing clients on
that alias during the image rollout; the primary Service can temporarily have
endpoints from the previous UDP-only image.

Enable the shared external Service with `logCollector.externalService.enabled`
and choose protocols with `ports.syslog.enabled` and `ports.syslogTcp.enabled`.
Legacy `tcpCollector.externalService.enabled` enables TCP on that shared Service
and retains its port settings. When only the legacy external Service is enabled,
its Service type, annotations and traffic policy are retained; when both are
enabled, the primary external Service settings take precedence. A pinned address
from either block is used, but conflicting addresses fail rendering. The chart
renders one external NetworkPolicy against the unified collector pods.

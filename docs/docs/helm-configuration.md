---
sidebar_position: 8
title: Helm Deployment and Configuration
---

For SPIRE compatibility and upgrade guidance, see [Migrating off SPIRE](./migrating-off-spire.md).

This guide shows how to deploy ServiceRadar via the bundled Helm chart. For sweep behavior, tuning, and concepts, see [Network Sweeps](./network-sweeps.md) and [SYN Scanner Tuning and Conntrack Mitigation](./syn-scanner-tuning.md).

:::note Chart version
`<chart-version>` below is a placeholder. Look up the current release before
deploying:

```bash
helm show chart oci://ghcr.io/carverauto/charts/serviceradar | grep '^version'
```

This page deliberately does not name a specific version: a hardcoded example
goes stale silently, and readers reasonably copy it as fact.
:::

Install/upgrade
- Namespace: create once: `kubectl create ns serviceradar` (or change `namespace` in chart values).
- Deploy from the official OCI chart (recommended):
  - `helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar --version <chart-version> -n serviceradar --create-namespace -f my-values.yaml`
- Test unreleased chart changes from a source checkout (chart development only; operators use the OCI chart above):
  - `helm upgrade --install serviceradar ./helm/serviceradar -n serviceradar -f my-values.yaml`
- Quick overrides without a file: add `--set` flags (examples below).
- Before upgrading a cluster that uses plaintext Erlang distribution, follow the
  [Erlang distribution TLS runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/agent-runbooks.md#kubernetes-erlang-distribution-tls).
- MCP (`/mcp`) is off by default. Enable with `--set webNg.mcpEnabled="true"`
  (the chart must template `SERVICERADAR_MCP_*` from that key; `extraEnv` cannot
  shadow it). Client setup
  (Codex, Claude Code, Grok) is in [MCP Integration](./mcp-integration.md).

OCI chart quick start
- Inspect chart metadata and defaults:
  - `helm show chart oci://ghcr.io/carverauto/charts/serviceradar --version <chart-version>`
  - `helm show values oci://ghcr.io/carverauto/charts/serviceradar --version <chart-version> > default-values.yaml` (reference only; put just the keys you change in `my-values.yaml`)
- Image tags follow the chart by default:
  - If you leave `global.imageTag` empty (the default), every first-party
    ServiceRadar image except `serviceradar-cnpg` (pinned by digest) uses the
    chart's `appVersion`, pulled as
    `ghcr.io/carverauto/serviceradar-<component>:v<chart-version>`.
    The chart and the application it deploys are released together, so
    `--version <chart-version>` alone selects matching images and needs no
    further configuration.
- Treat `global.imageTag` as an override, not a release selector:
  - If you set it, it must be `v<chart-version>` for the same `--version` you
    install. Any other tag drifts from the templates that chart version ships.
    To change releases, change
    `--version`.
- Pin images explicitly (immutable rollouts):
  - Pin per-service digests of those `v<chart-version>` images with
    `image.digests.*`.

HA profile overlay
- `values.yaml` stays conservative by default. Most stateful or queue-backed services start at `1` replica unless you opt into a larger topology.
- `values-ha.yaml` ships inside the published chart as a purpose-named HA overlay. Extract it from the chart version you install with `helm pull oci://ghcr.io/carverauto/charts/serviceradar --version <chart-version> --untar --untardir serviceradar-<chart-version>`, then apply it with `-f serviceradar-<chart-version>/serviceradar/values-ha.yaml`, before your own `-f my-values.yaml`, as the starting point for a multi-replica deployment.
- The HA overlay runs these at `3` replicas:
  - `core`
  - `webNg`
  - `agentGateway`
  - `datasvc`
  - `logCollector`
  - `logCollector.tcpCollector`
  - `trapd`
- **flowCollector** stays at **`replicaCount: 1`** (IPFIX/NetFlow template state is process-local) with **Recreate** and a **1 GiB RWO data PVC** so rehome/ownership/readiness markers survive pod replacement. Stream HA is `config.stream_replicas` (JetStream), not pod count.
- `bmpCollector` is not scaled by the HA overlay unless another values file sets it.
- The profile disables PVC-backed local state for the multi-replica services above where shared NATS/JetStream state is the real source of truth (flow-collector is the deliberate exception).

Optional public endpoint inventory
- `k8sInventory.enabled` (default `false`) deploys a cluster-plane collector that
  maps LoadBalancer / Gateway API public addresses to Services, routes, and
  backend pods. Helm creates the ServiceAccount, read-only ClusterRole, and
  Deployment together -- do not create the SA by hand for normal installs.
- Full IR workflow, Argo CD vs manual install notes, and RBAC details:
  [Kubernetes Public Endpoint Inventory](./k8s-public-endpoint-inventory.md).

NATS server logging
- `nats.debug` and `nats.trace` (both default `false`) set `debug` and `trace` in the nats-server configuration. Debug logs RAFT and ping-timer activity continuously on every server, and trace also logs every protocol message, so turn them on only while diagnosing the NATS cluster.

JetStream sizing values
- `nats.jetstream.profile` selects a sizing profile: `compact` (`max_file_store` 9G for a 10Gi PVC), `small` (default, 36G for the default 36Gi PVC), `medium` (100G for a 100Gi PVC) or `large` (500G for a 500Gi PVC), plus `tenant-2g` (2G) for hosted tenant plans. With `nats.replicas` of 1 or 2, `small`, `medium` and `large` use their single-server size table (the Docker Compose sizes); profiles without `singleServerSizes`, including `compact` and `tenant-2g`, reuse `sizes` for every server count. A profile sets `max_file_store` and supplies default sizes for profile-managed streams, KV buckets and object stores. [MQTT reservations](#native-nats-mqtt) have separate defaults. For profile-managed sizes, an explicit value wins, and so does `nats.jetstream.maxFileStore`. The chart renders `max_file_store` as an exact byte count (NATS reads `G` as 10^9 and `Gi` as 2^30).
- `compact` is supported only for new deployments, pilots and other low-data installs. It is not a supported downgrade target from `small` or a larger profile: existing streams and buckets can retain larger limits when their stored data exceeds a compact cap, so the desired profile budget does not prove that a downgrade will fit. Use `small` or larger for any install that has accumulated data beyond compact's stream caps.
- The chart checks the budget at render time: `helm template` and `helm upgrade` fail, listing every reservation, when the most loaded NATS server would reserve more than 85% of `max_file_store`. `nats.jetstream.allowOvercommit: true` skips that check and also emits `allow_overcommit: true` in the NATS server JetStream config block so the NATS server itself will not enforce reservation accounting (without this, NATS rejects stream and object-store placement when available `max_file_store` is exhausted). `flows` and `ARANCINI_CAUSAL` are always counted at the collector size, even when the collector is disabled.
- The chart also fails when `max_file_store` exceeds 94% of `nats.persistence.size`, and `allowOvercommit` does not skip it. A profile never resizes the NATS PVC; moving a live install to a larger profile follows the volume-expansion runbook at `docs/nats-jetstream-profile-runbook.md` in the repository.
- EventWriter streams: `core.eventWriter.streams.<stream>.maxBytes` for `metrics`, `k8s_inventory`, `analytics_predictions`, `mtr_results`, `scan_results`, `trivy_reports`, `notifications` (the `NOTIFICATIONS` stream), `exposure_transitions` (the `EXPOSURE_TRANSITIONS` stream of vulnerability assessment transitions), `exposure_dimensions` (the `EXPOSURE_DIMENSIONS` stream of CVE and package descriptions), `addon_records` (the `ADDON_RECORDS` stream of records native add-ons relay, with `.replicas`; the budget counts it at no fewer than the profile's replicas because core never lowers an existing stream's replicas), `telemetry_edge_record_v1_bulk`, `telemetry_edge_record_audit_v1_bulk`, `telemetry_edge_record_security_quarantine_v1_bulk`, `telemetry_edge_record_dlq_v1_bulk`, and `telemetry_edge_record_recovery_v1` (the primary, audit, security-quarantine, dead-letter, and recovery edge-record streams; the recovery stream must reserve at least 4 MiB; see `docs/edge-record-quarantine-runbook.md` and `docs/edge-record-dead-letter-runbook.md`), and the EventWriter fallbacks for `flows` and `ARANCINI_CAUSAL` (with `.replicas`). Object stores: `webNg.pluginStorage.jetstreamMaxBucketBytes`, `webNg.fieldSurveyArtifactStore.jetstreamMaxBucketBytes` and `core.threatIntelRawPayloadStore.jetstreamMaxBucketBytes`. Every profile also reserves a fixed 64 MiB, three-replica (capped by available NATS servers) `EXPOSURE_RECOVERY` stream. That reservation is not a `core.eventWriter.streams` size.
- The shared `events` stream is created and reconciled by multiple services. The important knobs are:
  - `logCollector.streamReplicas`
  - `logCollector.streamMaxBytes` (profile default: 2 GiB in `small`)
- Dedicated **`flows`** stream (owned by flow-collector; isolated from logs/OTEL on `events`):
  - `flowCollector.config.stream_name` (default `flows`)
  - `flowCollector.config.stream_replicas`
  - `flowCollector.config.stream_max_bytes` (profile default: 8 GiB in `small`)
  - `flowCollector.config.stream_max_age_secs` (default 6h)
  - EventWriter consumers use concrete `flows.raw.<name>` leaves only; do not put
    ownership wildcards such as `flows.raw.>` / `flows.>` / `*.>` in collector
    subjects (collector validation rejects them). Host-slice subjects are not
    EventWriter flow consumers; attribution joining is out of scope for this chart.
- Datasvc owns the KV/object streams and now reconciles both replica count and reserved capacity:
  - `datasvc.jetstreamReplicas`
  - `datasvc.bucketMaxBytes` (profile default: 1 GiB in `small`)
  - `datasvc.objectMaxBytes`
  - `datasvc.objectStoreBytes` (profile default: 4 GiB in `small`)
- The example HA profile intentionally shrinks those reserved capacities compared to the generic chart defaults so `events` can run at `3` replicas without exhausting the JetStream account's file-store budget.
- Agent release object cleanup is enabled by default through `objectStoreRetention`; it keeps the most recently imported release plus any releases still referenced by active rollout state.
- `bmpCollector` is scaled to `3` pods in the example profile, but its dedicated causal-overlay stream still uses `bmpCollector.config.streamReplicas=1`. That is an explicit sizing choice, not a pod-level HA limitation.

For workload identity configuration and legacy value migration, see [Migrating off SPIRE](./migrating-off-spire.md#neutral-chart-values).

Key values: topology graph (`dgraph`, `graph`)
- `dgraph.enabled` defaults to `true`. The chart installs Dgraph (Zero + Alpha)
  as a subchart, generates its ACL credential, mints its TLS Secrets, and
  applies the topology schema through a post-install Job.
- Those Secrets are ordinary `kubernetes.io/tls` objects (`dgraph-ca` and the
  Alpha TLS Secret the subchart mounts). The chart creates them on install and
  reuses the same bytes on upgrade. A tenant cluster does not need cert-manager
  for Dgraph. Public HTTPS is issued separately.
- To reuse a Dgraph cluster you already run, set `dgraph.enabled=false` and
  `dgraph.external.host`. Its ACL credential comes from a Secret that already
  exists in the namespace (`dgraph.external.credentialsSecret`), never from a
  chart value.
- Dgraph is the only topology graph. A release with `dgraph.enabled=false` and
  no `dgraph.external.host` fails to render rather than running without
  topology.
- **Dgraph Alpha memory.** When overriding `dgraph.alpha.resources.limits.memory`,
  tune `dgraph.alpha.extraEnvs` with it. The standalone Dgraph chart profiles
  use the same keys without the `dgraph.` prefix. These Kubernetes profiles target
  about 81% of the Alpha container limit with the soft Go runtime memory target
  `GOMEMLIMIT`, leaving headroom for memory outside the Go runtime's accounting.
  `DGRAPH_ALPHA_CACHE` sets an explicit posting-list cache size and enables
  `remove-on-update` so writes evict cached lists. These settings are supplied
  through the environment so an `extraFlags` override preserves them.
- The store layout, credential handling, and the reset procedure are in
  [Network Topology](./network-topology.md).

Key values: `sweep`

The chart exposes the full sweep configuration tree (`sweep.networks`,
`sweep.ports`, `sweep.modes`, `sweep.tcp.*`, `sweep.icmp.*`, and related tuning
knobs). Rather than duplicate that reference here, see:

- [Network Sweeps](./network-sweeps.md) -- sweep concepts, modes, and behavior.
- [SYN Scanner Tuning and Conntrack Mitigation](./syn-scanner-tuning.md) -- the
  per-knob reference for `sweep.tcp` SYN-scan tuning and conntrack mitigation.

Inspect the current defaults for your chart version with
`helm show values oci://ghcr.io/carverauto/charts/serviceradar --version <chart-version>`.

## Native NATS MQTT

The chart leaves MQTT off by default. With the bundled NATS broker and
`nats.certificateAuthorization.enabled=true`, set `nats.mqtt.enabled=true`
to add an MQTT 3.1.1 listener to the NATS Service and enable the
[AXIS event pipeline](./data-pipeline.md#axis-camera-events).

- The listener uses TLS on TCP port 8883 by default. Set `nats.mqtt.port` to
  change the port and `nats.mqtt.tls.extraDnsNames` to add server certificate
  names. Set `nats.mqtt.tls.verify=true` to require client certificates.
  For isolated labs only, plaintext requires both `nats.mqtt.tls.enabled=false`
  and `nats.mqtt.tls.allowInsecurePlaintext=true`, with verification off.
- With `networkPolicy.enabled=true`, populate `nats.mqtt.networkPolicy.allowedCIDRs`
  or `nats.mqtt.networkPolicy.allowedNamespaces` to allow those sources on
  the listener port. Empty lists add no MQTT ingress rule.
- Check JetStream headroom before upgrading. Enabling MQTT adds the
  `MQTT_EVENTS` reservation from `nats.mqtt.stream.maxBytes` and
  `nats.mqtt.stream.replicas` (256 MiB and one replica by default).
  `nats.mqtt.qos1.enabled=true` adds a separate budget allowance for internal
  `$MQTT_*` streams using `nats.mqtt.qos1.maxBytes` and
  `nats.mqtt.qos1.replicas` (256 MiB and three replicas by default).

## Public web and edge-agent endpoints

ServiceRadar publishes two independent paths during agent onboarding:

| Path | Helm values | Used for |
| --- | --- | --- |
| Public web/API | `webNg.host`, `webNg.publicUrl` | Browser access, Phoenix URL generation, the generated `--core-url`, and the API origin signed into onboarding tokens |
| Agent gateway | `webNg.gatewayAddress`, `agentGateway.publicHostname` | The `gateway_addr` and default TLS server name placed in the downloaded bundle, plus the public artifact endpoint |

### Canonical public web origin

- Set `webNg.host` to the public web DNS name and `webNg.publicUrl` to its bare
  HTTPS origin. Do this even when `gatewayApi.host` or `ingress.host` has the
  same value; keeping the application origin explicit prevents an exposure
  change from altering newly issued onboarding tokens.
- Set `webNg.publicUrl` to the bare, externally reachable HTTPS origin, with no
  path, query, fragment, or credentials (for example,
  `https://serviceradar.example.com`). A trailing root slash is canonicalized
  away. Only the standard HTTPS port 443 is supported.
- This is the canonical origin embedded in edge onboarding tokens and generated
  [enrollment commands](./edge-agent-onboarding.md#3-enroll-the-host). It also
  drives Phoenix external URL generation. Never use an in-cluster Service name here.
- When `webNg.publicUrl` is empty, the chart falls back through `webNg.host`,
  `ingress.host`, and `gatewayApi.host`. Set `webNg.publicUrl` explicitly in
  production so changing the exposure implementation does not change issued
  tokens.

```yaml
webNg:
  host: serviceradar.example.com
  publicUrl: https://serviceradar.example.com
```

### Edge gateway address

- Set `webNg.gatewayAddress` to the externally reachable agent-gateway
  `host:port`, normally TCP `50052`. It is not an HTTP URL and it need not use
  the web hostname.
- Set `agentGateway.publicHostname` to the same DNS name, without a port. The
  chart uses this hostname for the public artifact URL on
  `agentGateway.service.artifactPort` (default `50053`). The bundle's TLS server
  name defaults to the host in `webNg.gatewayAddress`; ensure the certificate
  presented by the gateway is issued or reissued with that name.
- If `webNg.gatewayAddress` is unset, the chart derives `<web-host>:50052` from
  the public web host. That fallback is correct only when the same L4 address
  actually exposes the agent-gateway port. It does not make an HTTP-only
  Gateway listen on `50052`.

Choose one exposure pattern:

1. **Dedicated agent-gateway LoadBalancer.** Give the Service a dedicated DNS
   name, expose `50052` and `50053`, and point `webNg.gatewayAddress` at it.

   ```yaml
   webNg:
     host: serviceradar.example.com
     publicUrl: https://serviceradar.example.com
     gatewayAddress: agent-gateway.example.com:50052

   agentGateway:
     publicHostname: agent-gateway.example.com
     service:
       type: LoadBalancer
       annotations:
         external-dns.alpha.kubernetes.io/hostname: agent-gateway.example.com.
   ```

2. **Shared Gateway API data plane.** Route the agent-gateway ports through the
   same Envoy data-plane Service as the web endpoint. The parent Gateway must
   have TCP listeners for `50052` and `50053`; an `HTTPRoute` on `443` cannot
   carry this traffic. In `managed` mode the chart creates the listeners. In
   `attach` mode, enable `gatewayApi.agentGateway` and supply `parentRefs` for
   existing listener section names.

   ```yaml
   webNg:
     host: serviceradar.example.com
     publicUrl: https://serviceradar.example.com
     gatewayAddress: agent-gateway.example.com:50052

   agentGateway:
     publicHostname: agent-gateway.example.com
     service:
       type: ClusterIP

   # The existing Gateway must already define TCP listeners named
   # agent-grpc (50052) and agent-artifacts (50053).
   gatewayApi:
     enabled: true
     mode: attach
     host: serviceradar.example.com
     # Web HTTPS route. The existing Gateway listener must allow routes from
     # the ServiceRadar release namespace.
     parentRefs:
       - group: gateway.networking.k8s.io
         kind: Gateway
         name: serviceradar-shared-gateway
         namespace: serviceradar-system
         sectionName: https-web
     agentGateway:
       enabled: true
       grpc:
         parentRefs:
           - group: gateway.networking.k8s.io
             kind: Gateway
             name: serviceradar-shared-gateway
             namespace: serviceradar-system
             sectionName: agent-grpc
       artifacts:
         enabled: true
         parentRefs:
           - group: gateway.networking.k8s.io
             kind: Gateway
             name: serviceradar-shared-gateway
             namespace: serviceradar-system
             sectionName: agent-artifacts
   ```

   Every referenced listener must allow routes from the ServiceRadar release
   namespace. A cross-namespace `parentRef` to a Gateway is authorized by that
   listener's `allowedRoutes`; a `ReferenceGrant` is needed only if a route also
   refers to a backend in a different namespace.

For a shared public IP, both DNS names can resolve to that IP. Using a dedicated
gateway DNS name remains useful because the bundle and certificate identity do
not then depend on the web hostname. Confirm the chosen address accepts both
ports before issuing onboarding packages.

Key values: in-cluster agent storage
- `agent.checkersStorage`: PVC-backed checker config at `/var/lib/serviceradar/checkers`.
- `agent.cacheStorage`: PVC-backed agent cache at `/var/lib/serviceradar/cache`.
- `agent.runtimeStorage`: PVC-backed managed release runtime at `/var/lib/serviceradar/agent`.

Keep these enabled in production. The agent writes mutable config caches and
managed release payloads under `/var/lib/serviceradar`; without PVC-backed
storage those writes count against pod ephemeral storage and can trigger
evictions under disk pressure.

Example:

```yaml
agent:
  checkersStorage:
    enabled: true
    storageClassName: fast-rwo
  cacheStorage:
    enabled: true
    storageClassName: fast-rwo
    size: 1Gi
  runtimeStorage:
    enabled: true
    storageClassName: fast-rwo
    size: 5Gi
```

## Kubernetes NetworkPolicy (Recommended)

ServiceRadar stores and distributes network credentials (for example SNMP communities and API tokens) as part of discovery, polling, and inventory sync configuration. Even though the UI does not display secrets back to users, a compromised privileged account could still try to abuse configuration to trigger unexpected outbound traffic (for example by adding attacker-controlled targets and new discovery/polling profiles).

Enable an egress NetworkPolicy to reduce blast radius and make exfiltration harder. The bundled Helm chart can install a restrictive egress policy that:

- allows DNS (optional)
- allows in-namespace communication (optional)
- allows Kubernetes API server access (optional; auto-detects API endpoints via `lookup`)
- allows explicit destination CIDRs you provide (recommended)

Important notes:

- NetworkPolicy enforcement depends on your CNI (Calico, Cilium, etc). If your cluster does not enforce NetworkPolicy, enabling these values will not change runtime behavior.
- `networkPolicy.podSelector` sets the base selector. `podSelectorMatchAll: true` starts with every pod in the namespace. See [Add-on provisioning](https://github.com/carverauto/serviceradar/tree/staging/helm/serviceradar#add-on-provisioning) for the dedicated-policy exclusion.
- Edge hosts running `serviceradar-agent` outside Kubernetes need their own egress controls (host firewall/VPC/NACL). This policy only governs Kubernetes workloads.
- External telemetry collectors have dedicated pod-scoped ingress policies. Use them for syslog, NetFlow, sFlow, SNMP traps, and BMP so opening a collector port does not also expose unrelated workloads. See [Kubernetes External Ingestion](./kubernetes-ingestion.md).
- Plugins and integrations that call public services need explicit egress. For AlienVault OTX, allow `otx.alienvault.com` with an FQDN-aware policy. Its CDN addresses rotate, so a static `allowedCIDRs` entry requires ongoing DNS resolution and CIDR maintenance.
- Control-plane notification webhooks (Discord, Slack, Teams, generic HTTPS) egress from the `core` pods. `webNg.obanQueues.notifications` defaults to 0, so web-ng does not run dispatch and does not publish the `notifications.*` firehose. Kubernetes NetworkPolicy cannot match FQDNs, so add the current CDN CIDR for each destination to `networkPolicy.egress.allowedCIDRs`. Discord incoming webhooks currently land on Cloudflare `162.159.128.0/18` (resolved 2026-08-13); if a Discord test send times out with `timeout contacting discord.com`, re-resolve `discord.com:443` and update that CIDR.

Example:

```yaml
networkPolicy:
  enabled: true
  podSelectorMatchAll: true
  ingress:
    allowSameNamespace: true
    allowedCIDRs:
      - "10.0.0.0/8"
      - "192.168.0.0/16"
    flowCollectorExternal:
      enabled: true
      allowedCIDRs:
        - "10.0.0.0/8"
    logCollectorExternal:
      enabled: true
      allowedCIDRs:
        - "10.0.0.0/8"
    trapdExternal:
      enabled: true
      allowedCIDRs:
        - "10.0.0.0/8"
    bmpCollectorExternal:
      enabled: true
      allowedCIDRs:
        - "10.0.0.0/8"
  egress:
    allowDNS: true
    allowKubeAPIServer: true
    allowDefaultNamespace: true
    allowSameNamespace: true
    allowedCIDRs:
      - "10.0.0.0/8"
      - "192.168.0.0/16"
```

## WebRTC TURN Relay

Camera live view over WebRTC needs a TURN relay when browsers cannot reach
the peer inside the cluster. The chart can mint per-viewer TURN credentials
(`webrtc.iceCredentials`) and deploy an optional TURN relay
(`webrtc.turnServer`) behind the Gateway API gateway or a LoadBalancer:

```yaml
webrtc:
  iceCredentials:
    backend: static_secret
    staticSecret:
      existingSecretName: serviceradar-webrtc-turn
  turnServer:
    enabled: true
    externalHostname: turn.example.com
```

Both are off by default. The shared secret comes from an operator-created
Secret and is never a value. See [WebRTC TURN Relay](./webrtc-turn-relay.md)
for the full values reference, exposure, DNS, certificates, NetworkPolicy and
verification.

## Gateway API Syslog

When `gatewayApi.enabled=true`, the chart can attach syslog to a shared Gateway API UDP listener. This is the preferred way to receive syslog in clusters that already have a shared Envoy Gateway because it avoids allocating another collector address.

Example:

```yaml
gatewayApi:
  enabled: true
  mode: attach
  syslog:
    enabled: true
    parentRefs:
      - group: gateway.networking.k8s.io
        kind: Gateway
        name: serviceradar-shared-gateway
        namespace: serviceradar-system
        sectionName: syslog-udp
```

The parent Gateway must expose a UDP listener named by `sectionName`, and the ServiceRadar namespace must be allowed by that listener. If NetworkPolicy is enabled, allow ingress from the Gateway data-plane namespace because traffic reaches the log collector from Envoy pods.

Optional (Calico): log and deny unmatched egress

If you run Calico, you can enable a Calico `NetworkPolicy` that logs denied egress before denying it:

```yaml
networkPolicy:
  calicoLogDenied:
    enabled: true
    selector: "app.kubernetes.io/part-of == 'serviceradar'"
    order: 1000
```

## CNPG WAL and Checkpoint Tuning

PostgreSQL forces a checkpoint every `max_wal_size / (2 + checkpoint_completion_target)`.
At PostgreSQL's stock `max_wal_size=1GB` that is 353 MB of WAL, which on a busy
ServiceRadar deployment meant a checkpoint roughly every 14 seconds -- and under heavy
ingest every 10 seconds, with every database backend blocked on `LWLock:WALWrite`. The
chart therefore sizes the WAL budget instead of inheriting the defaults.

`pg_wal` shares the CNPG data volume (the chart declares no separate `walStorage`), so
three parameters derive from `cnpg.storageSize` and are bounded relative to it:

| `cnpg.storageSize` | `max_wal_size` | `min_wal_size` | `max_slot_wal_keep_size` |
|---|---|---|---|
| 10Gi | 1GB | 256MB | 5GB |
| 20Gi | 1GB | 256MB | 10GB |
| 30Gi | 2GB | 256MB | 10GB |
| 50Gi | 3GB | 384MB | 15GB |
| 100Gi | 7GB | 896MB | 30GB |
| 200Gi | 8GB | 1024MB | 60GB |
| 250Gi (default) | 8GB | 1024MB | 75GB |
| 1Ti | 8GB | 1024MB | 307GB |

`max_wal_size` is 7% of the volume clamped to `[1GB, 8GB]`; `min_wal_size` is an eighth
of that clamped to `[256MB, 1024MB]`; `max_slot_wal_keep_size` stays at its established
~30% policy, floored at 10GB but never more than half the volume.

The 1GB floor on `max_wal_size` is deliberate: an install of roughly 28Gi or less keeps
PostgreSQL's own default and spends no extra WAL disk. Such deployments get no checkpoint
relief -- you cannot spend disk you do not have -- and should raise `cnpg.maxWalSize`
explicitly if their volume can afford it.

Because these derive from `cnpg.storageSize`, **that value must track the real
provisioned volume.** A `storageSize` that has drifted below the actual disk under-sizes
three parameters rather than one.

### Overrides

Each has an escape hatch, and setting the PostgreSQL parameter directly always wins:

```yaml
cnpg:
  maxWalSize: ""            # e.g. "16GB"
  minWalSize: ""            # e.g. "2048MB"
  maxSlotWalKeepSize: ""    # e.g. "250GB"
  postgresqlParameters:
    max_wal_size: "16GB"    # takes precedence over cnpg.maxWalSize
```

Use PostgreSQL units (`GB`, `MB`), not Kubernetes resource units (`Gi`, `Mi`).

### Cost and rollout

Fresh installs that leave `cnpg.storageSize` unset request 250Gi. An upgrade
that still relies on the previous built-in default also renders a 250Gi request;
pin `cnpg.storageSize` before upgrading if the installation must keep another
declared size.

Worst-case `pg_wal` use is roughly `2 x max_wal_size` plus the slot cap. On the 250Gi
default that amounts to about 91GB of the volume at worst case, so check free space on
the data volume before upgrading an install already near its high-water mark.

All of these parameters, plus `checkpoint_timeout`, `checkpoint_completion_target`,
`wal_compression` and `log_parameter_max_length`, apply by SIGHUP reload. Changing them
does **not** restart any CNPG pod and does not trigger a switchover.

Note that this budget does not bound WAL end-to-end: when `cnpg.backup.enabled` is true,
WAL awaiting archival is held by neither `max_wal_size` nor `max_slot_wal_keep_size`, so
a failing object-store archive can still fill the volume.

After a rollout, confirm convergence with `pg_stat_checkpointer`: `num_timed` should rise
and `num_requested` should fall toward zero. `num_requested` dominating means checkpoints
are still being forced by WAL volume rather than by the timer.

## CNPG PgBouncer Pooler

Kubernetes installs can enable a CNPG-managed PgBouncer pooler through the Helm
chart. This deploys a `postgresql.cnpg.io/v1` `Pooler` resource and routes
PgBouncer-safe runtime database clients through the generated pooler service.
Schema migrations, bootstrap jobs, and other DDL/admin paths continue to use the
direct CNPG RW service.

Example:

```yaml
cnpg:
  pooler:
    enabled: true
    instances: 3
    poolMode: transaction
    ha:
      podAntiAffinity:
        enabled: true
        type: preferred
    monitoring:
      podMonitor:
        enabled: true
    route:
      core: true
      webNg: true
    parameters:
      ignore_startup_parameters: "search_path"
      max_client_conn: "2000"
      default_pool_size: "40"
      reserve_pool_size: "10"
```

Operational notes:

- Transaction pooling requires clients to avoid named prepared statements. The
  chart sets `DATABASE_PREPARE=unnamed` for `core` and `web-ng` when those
  workloads are routed through the pooler.
- CNPG PgBouncer presents the PostgreSQL server certificate. When `verify-full`
  is enabled, the chart connects to the pooler service but sets
  `CNPG_TLS_SERVER_NAME` to the direct CNPG RW service name for routed Elixir
  workloads so hostname verification remains strict.
- Ecto sends `search_path` as a PostgreSQL startup parameter. The pooler defaults
  include `ignore_startup_parameters=search_path`; keep the database role
  search path configured server-side for routed workloads.
- PgBouncer is deployed as an HA access layer by default with three Pooler pods
  and preferred pod anti-affinity. Set `cnpg.pooler.ha.podAntiAffinity.type=required`
  only when the cluster has enough nodes to satisfy strict placement.
- Enable `cnpg.pooler.monitoring.podMonitor.enabled=true` when Prometheus
  Operator is installed. The scraper targets the CNPG PgBouncer exporter on port
  `metrics` and exposes the `cnpg_pgbouncer_` metric family.
- Keep migrations and bootstrap direct to `cnpg-rw`; PgBouncer transaction
  pooling is not appropriate for DDL, extension setup, or migration locks.

## Optional StarRocks Analytics

`analytics.starrocks.*` enables an opt-in telemetry warehouse for flows, scalar
metrics, logs, event history, and further append-only datasets, including BMP
routing events. It is off by default. NetFlow requires it: the chart refuses
to render `flowCollector.enabled` unless `analytics.starrocks.enabled` is set.
Flow storage, acknowledgement and the historical-attribution limitation are
documented in
[NetFlow: Flow storage and delivery](./netflow.md#flow-storage-and-delivery).
BMP routing events are warehouse-only while StarRocks is enabled; the table
and retention contract is in `k8s/starrocks/README.md`. So are scalar metrics,
MTR and OTel metrics and traces.

`analytics.starrocks.enabled` is the only switch. While it is set, every
telemetry dataset, logs and events included, is written to and read from the
warehouse only; while it is not, from CNPG only. Nothing is shadowed into the
other store, and turning the warehouse on does not copy the history CNPG
already holds. For inventory vulnerability findings and causal predictions,
`AnalyticsOwner` keeps the state needed for the next transition in CNPG and
publishes lifecycle events to JetStream for delivery to the selected store.
`analytics.starrocks.shadowDatasets` was removed; the chart refuses to render
while it is set, including an empty list. Delete it from your values.
`analytics.starrocks.cutoverDatasets`, the former per-dataset list, no longer
has any effect: the chart ignores it and says so in its install notes. Delete it
too. An installation whose list left `logs` or `events` out kept those datasets
in CNPG; after the upgrade they are written to and read from the warehouse, and
the rows already in CNPG stay there unread until their retention expires.

web-ng and core read these settings once at boot, so the chart stamps a digest
of `analytics.starrocks.*` on both pods: a `helm upgrade` that changes a
setting rolls them without a manual restart. Disabling the warehouse moves
writes and reads back to CNPG, which does not hold what was written while it was
enabled.

The StarRocks Frontend is never reached passwordless. With
`analytics.starrocks.enabled=true` the chart **fails to render** unless
`analytics.starrocks.catalog.fePasswordSecretName` names a Secret in the release
namespace whose key `analytics.starrocks.catalog.fePasswordSecretKey` (default
`password`) holds the Frontend `root` password:

```text
analytics.starrocks.catalog.fePasswordSecretName is required when
analytics.starrocks.enabled=true: ...
```

There is no value that turns this off. core, web-ng (EventWriter Stream Load and
the warehouse reader) and the catalog and storage-volume Jobs all read that one
Secret as `SERVICERADAR_STARROCKS_PASSWORD` / `FE_PASSWORD`. Its value must be
byte-identical to the StarRocks operator's `initPassword` Secret and to the live
`root` password, because the StarRocks pods use the operator's copy to rejoin the
cluster whenever they restart. Creating both Secrets for a new cluster, and the
ordered procedure that converts an installation already running passwordless
(generate, create both Secrets, verify the rendered Deployment, set the password
by SQL, upgrade the cluster release, roll ServiceRadar, verify), are in
`k8s/starrocks/README.md` under "Frontend root password". Check the rendered
Deployment rather than the values: GitOps parameter overrides, such as an Argo CD
`.argocd-source-<app>.yaml` in the chart directory, are applied after values
files and win silently.

`k8s/starrocks/network-policy.yaml` restricts ingress to the StarRocks namespace
to its own pods plus namespaces labelled
`serviceradar.carverauto.dev/starrocks-client: "true"` on ports 9030, 8030 and
8040. Label the ServiceRadar namespace before applying it.

### Installing the StarRocks warehouse

This chart does not install StarRocks; it connects to a warehouse you run. The
supported install is the StarRocks operator chart with the values files in
[`k8s/starrocks`](https://github.com/carverauto/serviceradar/blob/staging/k8s/starrocks/README.md).
That README carries the commands; this section is what to decide before running
them.

**Pick a profile once.** StarRocks fixes `run_mode` when its first frontend
starts, so switching later means reinstalling the warehouse.

| Profile | Values files | Use it when |
| --- | --- | --- |
| Shared-nothing | `values-cluster.yaml` | Default. 3 frontends and 3 backends that keep table data on their own volumes. No object storage needed. |
| Shared-data | `values-cluster.yaml` + `values-cluster-shared-data.yaml` | You have an S3-compatible bucket. 3 frontends and 3 compute nodes that keep table data in the bucket and a cache on local volumes. |

Both base profiles use the `local-path` StorageClass. For the prerequisite
and first-install overrides, see the
[StarRocks profile reference](https://github.com/carverauto/serviceradar/blob/staging/k8s/starrocks/README.md#starrocks-operator).

**Shared-data cache disk.** Use the default auto-sized cache when the cache
shares a disk with the rest of the node. Use
`values-cluster-shared-data-dedicated-cache.yaml` only when its data claims
provision on dedicated disks. The
[cache runbook](https://github.com/carverauto/serviceradar/blob/staging/k8s/starrocks/README.md#data-cache-disk)
covers StorageClass flags, capacity, and how to upgrade an existing cluster.

**ServiceRadar values.** Set `analytics.starrocks.enabled: true` and
`analytics.starrocks.catalog.fePasswordSecretName` (above). The
`analytics.starrocks.fe.*` defaults match the release and namespace names the
README installs. A shared-data warehouse also needs a bucket. The chart's
Job creates a StarRocks storage volume from the bucket and makes it the
default on install and upgrade.

```yaml
analytics:
  starrocks:
    enabled: true
    profile: sharedData
    catalog:
      fePasswordSecretName: serviceradar-starrocks-fe
    sharedData:
      objectStorageBucket: <bucket>
      objectStorageEndpoint: <s3-endpoint-host>
      objectStorageRegion: <region>
      objectStoragePrefix: starrocks
      # Secret in the release namespace with keys access_key_id and
      # secret_access_key.
      secretName: <object-store-secret>
```

The chart refuses to render `profile: sharedData` without `objectStorageBucket`
and `secretName`. Use a bucket of its own, never the CNPG backup destination.
The Job creates the volume only if it does not exist yet, so changing these
values later does not move an existing warehouse to another bucket.

**What core does on its own.** Core creates and migrates the warehouse
schema at startup, rebuilds eligible telemetry tables, applies dataset
retention, and manages the runtime memory settings below. See the
[schema runbook](https://github.com/carverauto/serviceradar/blob/staging/k8s/starrocks/README.md#schema)
for migration behavior and disk requirements.

**Supported versions.** The Kubernetes profiles pin StarRocks 4.2.1 with
operator and chart 1.11.7. Docker Compose ships
`starrocks/allin1-ubuntu:3.5.21`. A 3.5 warehouse, on Kubernetes or Compose,
moves to 4.2 through
[the staged upgrade runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/starrocks-upgrade.md)
(3.5.21 to 4.0.17 to 4.1.8 to 4.2.1); do not apply the 4.2.1 values to a 3.5
cluster in one step. The README in `k8s/starrocks` also documents the root
password, the CNPG JDBC catalog and its reader role, and memory sizing. Per-key
defaults, including retention, are commented in the chart's `values.yaml`.

### Memory

Size each StarRocks backend or compute node's `mem_limit` as its memory limit
minus a fixed 3 GiB reserve, written as a percentage (70% of a 10Gi limit).
`mem_limit` is read only from the node's config file. The other memory settings
ServiceRadar needs are applied by core at runtime when the node reports them
as mutable: `datacache_mem_size`, `update_memory_limit_percent` and, on
shared-data compute nodes, `lake_tablet_metadata_cache_limit_percent` and
`lake_segment_metadata_cache_limit_percent` on StarRocks 4.2+ (4% each, 8%
combined vs 4.2's 15% default) or `lake_metadata_cache_limit` on StarRocks
4.1.x (removed in 4.2). Before StarRocks 4.1.8,
`update_memory_limit_percent` requires a node config change and restart.
Core sizes these settings from each node's process limit and re-applies them
after a node restarts. Core's cluster health reports each node's memory reserve
and warns below 2.5 GiB. The warehouse user needs
`OPERATE` or `NODE` on `SYSTEM` and `UPDATE` on `information_schema.be_configs`
(the default `root` user has both); without them core logs a warning and the
warehouse keeps working on StarRocks' defaults.

## Deployment Provisioning

ServiceRadar does not provision per-customer workloads from inside the Helm chart.
Each deployment is self-contained. In managed environments, a separate control
plane provisions namespaces, CNPG accounts, and NATS accounts, then installs the
chart for that deployment.

After the application is ready, use the supported
[provisioning API](./ansible-provisioning-api.md) or
[Terraform provider](./terraform-provider.md) for its bounded application resources.
Follow [Declarative environments](./declarative-environments.md) for the ordered
installation, identity bootstrap, configuration, and recovery workflow.

## Mapper Discovery Settings

Configure mapper jobs through [Discovery settings](./discovery.md#select-discovery-targets)
or the supported admin API. Do not seed CNPG directly. The current Terraform
provider does not manage mapper discovery resources.

## Device Enrichment Rule Overrides

Core always ships with built-in enrichment rules. You can mount filesystem overrides that load from `/var/lib/serviceradar/rules/device-enrichment`.

Enable override mounting in values:

```yaml
core:
  deviceEnrichment:
    rulesDir: /var/lib/serviceradar/rules/device-enrichment
    filesystemOverrides:
      enabled: true
      existingConfigMap: serviceradar-device-enrichment-rules
      # Optional alternatives:
      # existingSecret: serviceradar-device-enrichment-rules
      # existingClaim: serviceradar-device-enrichment-rules
```

ConfigMap example:

```bash
kubectl create configmap serviceradar-device-enrichment-rules \
  -n serviceradar \
  --from-file=ubiquiti-overrides.yaml=./ubiquiti-overrides.yaml
```

Apply/verify:

```bash
helm upgrade --install serviceradar oci://ghcr.io/carverauto/charts/serviceradar \
  --version <chart-version> -n serviceradar -f my-values.yaml
kubectl logs deploy/serviceradar-core -n serviceradar | rg "Device enrichment rules loaded"
```

Rollback to built-ins:

```yaml
core:
  deviceEnrichment:
    filesystemOverrides:
      enabled: false
```

UI management:

- Open **Settings -> Network -> Device Enrichment**.
- Use the typed rule editor to create/update/delete rules.
- The editor rejects rule files that exceed the YAML decoder's heap limit,
  15-second timeout or 4 MiB decoded size limit. These limits do not apply
  when core loads mounted rules directly at startup.
- For writable UI-managed rules in Kubernetes, back the mount with a PVC (`existingClaim`) rather than ConfigMap/Secret.

## Outbound Mail

Configure SMTP in the Web UI: **Settings -> Mail**. That is the operator
path. See [Outbound Mail](./outbound-mail.md) for Local vs Test vs SMTP and
the field-by-field setup.

The `core.mailer` block below is a **fallback** for automation. An enabled
Settings -> Mail row overrides it. Do not put a mailbox password in values;
the UI stores credentials encrypted.

```yaml
# Fallback only. Prefer Settings -> Mail.
core:
  mailer:
    # "smtp", "local", "sendgrid", ... Leave empty to infer SMTP from `relay`.
    adapter: ""
    relay: "smtp.example.com"
    port: 587
    # HELO/EHLO name this deployment announces; empty lets the relay decide.
    hostname: ""
    auth: "if_available"     # always | never | if_available
    tls: "if_available"      # STARTTLS
    ssl: false               # implicit TLS (port 465)
    from:
      name: "ServiceRadar"
      email: "noreply@example.com"
    # Relay credentials come from an existing Secret, never from values.
    existingSecret: "serviceradar-smtp"
    usernameKey: "smtp-username"
    passwordKey: "smtp-password"
```

Create the credential Secret separately:

```bash
kubectl create secret generic serviceradar-smtp \
  -n serviceradar \
  --from-literal=smtp-username='serviceradar' \
  --from-literal=smtp-password='...'
```

The password is deliberately not a chart value. A password in `values.yaml` is a
password in the rendered manifest, in `helm get values`, and in whatever GitOps
repository holds the file.

The block renders into these container environment variables on
`serviceradar-core`:

| Variable | From | Meaning |
| --- | --- | --- |
| `SERVICERADAR_MAILER_ADAPTER` | `core.mailer.adapter` | `smtp`, `local`, `test`, or an API adapter name |
| `SMTP_RELAY_HOST` | `core.mailer.relay` | Relay hostname. Setting it alone selects the SMTP adapter |
| `SMTP_RELAY_PORT` | `core.mailer.port` | Default 587 |
| `SMTP_RELAY_HOSTNAME` | `core.mailer.hostname` | HELO/EHLO name |
| `SMTP_RELAY_AUTH` | `core.mailer.auth` | `always`, `never`, `if_available` |
| `SMTP_RELAY_TLS` | `core.mailer.tls` | STARTTLS mode |
| `SMTP_RELAY_SSL` | `core.mailer.ssl` | `true` for implicit TLS |
| `SMTP_RELAY_USERNAME` / `SMTP_RELAY_PASSWORD` | `core.mailer.existingSecret` | Relay credentials, by Secret reference |
| `SERVICERADAR_MAIL_FROM_NAME` / `SERVICERADAR_MAIL_FROM_EMAIL` | `core.mailer.from` | Default `From:` |

With none of this set, the mailer resolves to a non-delivering test adapter that
reports every send as successful. That is why an email notification channel
refuses to validate until a relay is configured here (or in Settings > Mail)
rather than looking healthy and paging nobody. An unrecognised
`SERVICERADAR_MAILER_ADAPTER` value fails the pod's boot with the accepted list,
which is a deployment that does not start rather than one that starts and mails
nowhere.

Also relevant for notifications: set `webNg.publicUrl` to the externally
reachable HTTPS origin of the web UI. Recent charts copy that value to
`SERVICERADAR_NOTIFICATION_ACTION_BASE_URL` on `web-ng` and `core` so
acknowledge / snooze / resolve links inside notifications resolve to a real
address. See the [Notifications Quickstart](./notification-quickstart.md).

## Prometheus Metrics Scraping and Authentication

The chart provides Prometheus `ServiceMonitor` resources when `observability.enabled` and `observability.prometheus.serviceMonitors.enabled` are `true`.

By default, `serviceradar-web-ng` serves metrics on a dedicated internal port (`webNg.metricsPort`, default `9090`). This internal listener is omitted from external Gateway and Ingress routes, allowing in-cluster Prometheus to scrape metrics without exposing them publicly.

On the public HTTP/HTTPS listener (port 4000), `/metrics` requires bearer token authentication:
- Unauthenticated requests to port 4000 return `401 Unauthorized`.
- Scrapes against port 4000 require an `Authorization: Bearer <token>` header.
- The bearer token is auto-generated in `serviceradar-secrets` under the `web-ng-metrics-token` key.
- If `observability.prometheus.serviceMonitors.targets.webNg.port` is changed to `http`, the chart automatically wires `bearerTokenSecret` to supply the token from `serviceradar-secrets`.

## Settings-Managed Runtime Feature Toggles

Operator-facing runtime feature switches are stored in CNPG
(`platform.runtime_feature_settings`) and propagate live across `web-ng` and
`core-elx` replicas without pod restarts. Existing Helm values and environment
variables remain supported as initial bootstrap defaults.

### Precedence

1. **Database override (`true` or `false`)**: authoritative across all replicas
   once saved in the Settings UI or via `PATCH /api/v1/settings/runtime-features/:group`.
2. **Bootstrap default (`NULL` in DB or no row yet)**: inherits the Helm/env
   value loaded at boot (or the compiled-in default when unset).
3. **Availability gate (read-only)**: deployment-level infrastructure or
   entitlement checks (sidecars, Secrets, mounted binaries, or local files such
   as `GeoLite2-City.mmdb`) always gate the effective enabled state.

To restore inheritance from the deployment's Helm/env bootstrap default, reset
the toggle in the Settings UI or send `null` for that key in
`PATCH /api/v1/settings/runtime-features/:group`.

### Toggle Groups

| Group (`:group`) | Toggle keys | Bootstrap Helm / env keys | Settings page | RBAC permission |
| --- | --- | --- | --- | --- |
| `mcp` | `mcp_enabled`, `mcp_client_credentials_enabled` | `webNg.mcpEnabled`, `webNg.mcpClientCredentialsEnabled` | `/settings/mcp-sessions` | `settings.mcp.manage` |
| `remote_access` | `remote_access_ssh_enabled`, `remote_access_browser_key_remember_enabled`, `remote_access_ssh_ca_signer_enabled`, `remote_access_ssh_host_key_skip_verify_enabled`, `remote_access_target_host_override_enabled`, `remote_access_target_port_override_enabled`, `remote_access_desktop_rdp_enabled`, `remote_access_app_enabled`, `remote_access_tcp_enabled` | `remoteAccess.*`, `SERVICERADAR_REMOTE_ACCESS_*` | `/settings/networks/host-keys`, `/settings/networks/desktop-targets` | `settings.remote_access_host_keys.manage` (SSH policies) or `settings.edge.manage` (desktop/app/TCP) |
| `prefix_tags` | `prefix_tag_enrichment_enabled`, `geo_tag_derivation_enabled` | `SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED`, `SERVICERADAR_GEO_TAG_DERIVATION_ENABLED` | `/settings/networks/prefix-tags` | `settings.prefix_tags.manage` |
| `geoip` | `geolite_city_enabled` | `GEOLITE_CITY_ENABLED` | `/settings/flows` | `settings.netflow.manage` |
| `artifact_sync` | `native_addon_auto_sync`, `first_party_plugin_auto_sync` | `webNg.nativeAddonImport.autoSyncEnabled`, `webNg.firstPartyPluginImport.autoSyncEnabled` | `/settings/agents/addons`, `/settings/agents/plugins/updates` | `settings.plugins.manage` |
| `artifact_retention` | `object_store_retention_enabled`, `object_store_retention_dry_run`, `dashboard_package_retention_enabled` | `objectStoreRetention.enabled`, `objectStoreRetention.dryRun`, `DASHBOARD_PACKAGE_RETENTION_ENABLED` | `/settings/data-retention` | `settings.data_retention.manage` |
| `identity_policy` | `sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, `topology_endpoint_identity_promotion_enabled` | `SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION` (`core.identity.*` chart keys are not rendered into `core-elx`) | `/settings/networks/inventory-cleanup` | `settings.networks.manage` |
| `catalog_refresh` | `bumblebee_catalog_refresh_enabled` | `bumblebeeCatalogRefresh.enabled` / `BUMBLEBEE_CATALOG_REFRESH_ENABLED` | `/settings/catalog` | `catalog.repositories.manage` |

Deployment-managed sidecars, entitlements, and secrets (`trivy`, `falco`,
`vantage`, `nvr`, SSH CA signer key mount and command, `sshCertificatePolicy`
Secret, WebRTC TURN shared secret, Cosign public keys, registry pull
credentials, and `GeoLite2-City.mmdb` storage/presence) remain Helm- and
Secret-managed. Docker container resource metrics (`collect_docker_metrics`) are
configured per Workload Identity add-on profile (`addons/workload-identity/config.schema.json`)
rather than in `/api/v1/settings/runtime-features`; see
[Workload Identity](./workload-identity.md#optional-docker-resource-metrics)
and [Sysmon Profiles](./sysmon-profiles.md#docker-hosts-and-nas-devices).


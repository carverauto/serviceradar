## Context

ServiceRadar already has the foundational building blocks for managed component identity and broker-enforced revocation:

- `ServiceRadar.Edge.ManagedComponent`, `ComponentCertificate`, `RevokedComponentCertificate`, and `ComponentCertificateAuthority` provide durable CNPG-backed PKIX certificate issuance, generation fencing, and fingerprint/component revocation (`add-managed-component-certificates`).
- `ServiceRadar.NATS.ManagedCertificateAuthorization` runs NATS authorization callout from `core-elx`, enforces stored/static subject grants, issues bounded jittered grants (`SERVICERADAR_NATS_CERTIFICATE_GRANT_TTL_SECONDS`), observes live connections via `$SYS.REQ.SERVER.*.CONNZ`, and immediately terminates revoked sessions via `$SYS.REQ.SERVER.*.KICK`.
- `add-zero-touch-hub-certificate-authorization` removes manual bootstrap steps for enabling NATS certificate authorization on chart installs by auto-adopting core platform certificates (`core`, `web-ng`, `agent-gateway`, `datasvc`, `telemetry-writer`, `nats`, etc.) via `ChartIdentityInventory`.
- PR #8134 unified native edge collector enrollment through `srctl`.

However, all **in-cluster collectors** (`flow-collector`, `log-collector`, `trapd`, `bmp-collector`, `gnmi-collector`, `k8s-inventory`, `trivy-sidecar`) are still treated as static infrastructure certs rather than enrolled collectors:

- `serviceradar-runtime-certs` stores one shared static private key per collector type and mounts it into every replica pod.
- `ManagedComponent.enroll` requires `host_agent_id` for collector types, preventing cluster workloads from enrolling through the collector lifecycle.
- `ChartIdentityInventory` adopts static certs only as `component_type = "nats-client"`, which never creates or links a `CollectorPackage` and never surfaces in `/admin/collectors`.
- `nats.certificateAuthorization.enabled` defaults to `false` in `helm/serviceradar/values.yaml`, leaving static mTLS `verify_and_map` without active revocation enforcement on fresh installs.

## Goals / Non-Goals

- **Goals**:
  - Every deployed collector -- whether in Kubernetes, Docker Compose, standalone host, or behind an edge NATS leaf -- enrolls through one control-plane identity model and appears automatically in `/admin/collectors` and `/api/admin/collectors`.
  - Eliminate shared static collector private keys in Kubernetes Secrets and across pod replicas. Every pod/container holds a locally generated private key and its own short-lived, auto-renewed PKIX certificate.
  - Support both **deployment-wide revocation** (kill switch that kicks all active replicas and blocks new pod startups until re-enrollment) and **single-instance revocation** (kicks one compromised pod without disrupting sibling replicas).
  - Enforce revocation at NATS by default (`nats.certificateAuthorization.enabled: true`) with zero manual bootstrap steps.
  - Surface live collector session presence (from NATS `CONNZ`), replica counts, certificate expiry, and Rotate / Revoke / Re-enroll controls through a unified API-first surface consumed by `/admin/collectors`, CLI (`srctl`), and MCP.
  - Preserve full parity for edge/leaf collectors (direct-to-hub and local-leaf offline WAN resilience).

- **Non-Goals**:
  - Introducing SPIRE, cert-manager CRDs, or an external PKI dependency as a prerequisite for Kubernetes enrollment (plain PKIX issued by `ComponentCertificateAuthority` remains the single trust anchor).
  - Migrating core control-plane infrastructure services (`nats-server`, `core`, `web-ng`, `agent-gateway`, `datasvc`, `telemetry-writer`, `cnpg`) off `ChartIdentityInventory` in this change; those remain managed as infrastructure identities so control-plane bootstrap has no circular dependency on itself.
  - Replacing NATS mTLS / certificate authorization with NATS user JWT `.creds` files for in-cluster collectors (plain PKIX + NATS auth callout is already the canonical broker identity mechanism; legacy JWT `.creds` remain supported where explicitly configured).

## Decisions

### Decision 1: Separate logical collector enrollment (`CollectorPackage` + `ManagedComponent`) from per-replica runtime identities (`CollectorInstance`)

A Kubernetes `Deployment` (for example `serviceradar-bmp-collector` with 3 replicas or `serviceradar-log-collector` with 3 replicas) represents **one logical collector** in `/admin/collectors` backed by **N live instances**.

- **Logical collector (`CollectorPackage` + `ManagedComponent`)**:
  - Owns `collector_type`, `deployment_mode` (`:kubernetes`, `:docker_compose`, `:edge_host`, `:edge_leaf`), `attestation_mode` (`:kubernetes_sa`, `:bootstrap_token`, `:host_agent`, `:enrollment_token`), placement metadata (`cluster_id` / `namespace` / `workload_name` / `site` / `edge_site_id`), `generation`, `blocked` state, and the canonical least-privilege NATS subject permissions for that `collector_type`.
  - Deterministic logical identity for cluster workloads: e.g. `k8s:<namespace>:<service_account>:<collector_type>` (and `compose:<project>:<service>:<collector_type>` for Docker Compose), so repeated pod restarts bind to the same logical collector rather than leaking duplicate rows in `/admin/collectors`.
  - `ManagedComponent.enroll` relaxes the `present(:host_agent_id)` validation so it applies ONLY when `attestation_mode == :host_agent`. Cluster and Compose collectors enroll with `attestation_mode: :kubernetes_sa` or `:bootstrap_token` and `host_agent_id: nil`.
- **Runtime instance (`CollectorInstance`)**:
  - New Ash resource in `ServiceRadar.Edge` (`platform.collector_instances`) belonging to `CollectorPackage` and `ManagedComponent`.
  - Stores `instance_id` (Kubernetes pod UID, Compose container/host instance ID, or host machine ID), `workload_name` (pod name / hostname), `node_name`, `image_digest` / `version`, `generation`, `current_certificate_fingerprint`, `certificate_expires_at`, `status` (`:enrolling`, `:connected`, `:stale`, `:revoked`, `:terminated`), `last_enrolled_at`, `last_renewed_at`, and `last_seen_at` (updated from NATS `CONNZ` observation by `ManagedCertificateAuthorization` -- no separate direct-to-DB heartbeat writes from collectors).
  - Each `ComponentCertificate` issued for an instance records `instance_id` alongside `component_id`, `generation`, `subject`, `fingerprint`, and validity timestamps.
  - Garbage collection: terminated instances whose pods are gone and whose certificates have expired are pruned after a configurable retention window (default 7 days, keeping revoked/audit history intact in `certificate_issuance_audit` and `revoked_component_certificates`).

**Alternatives considered**:
- *One `CollectorPackage` per pod*: Rejected. A 3-replica `log-collector` rolling update would churn 6 top-level rows in `/admin/collectors` on every deploy and make deployment-wide revocation tedious.
- *Shared certificate across all replicas of a Deployment*: Rejected. Cannot revoke a single compromised pod, requires storing private keys in a shared Kubernetes Secret, and makes `CONNZ` unable to distinguish which pod owns which session.

### Decision 2: Kubernetes Projected ServiceAccount Token (`TokenReview`) attestation for zero-touch cluster enrollment

In Kubernetes, each collector workload already runs under a dedicated `ServiceAccount` (`serviceradar-flow-collector`, `serviceradar-log-collector`, `serviceradar-trapd`, `serviceradar-bmp-collector`, `serviceradar-gnmi-collector`, `serviceradar-k8s-inventory`, `serviceradar-trivy-sidecar`).

Enrollment flow per pod:
1. Pod mounts a projected ServiceAccount token (`audience: serviceradar-collector-enrollment`, `expirationSeconds: 600`), the public deployment `root.pem` (read-only from a public CA ConfigMap/Secret projection -- NO private keys), and an in-memory `emptyDir` (`medium: Memory`, mode `0700`) at `/var/run/serviceradar/certs`.
2. An initContainer (`srctl collector enroll --mode kubernetes --output-dir /var/run/serviceradar/certs ...`) generates a fresh ECDSA P-256 or Ed25519 private key inside `/var/run/serviceradar/certs` (never leaves pod memory), builds a PKCS#10 CSR with a unique per-instance subject (`CN=collector.<collector_type>.<instance_short_id>,OU=Kubernetes,O=ServiceRadar`), and sends `POST /api/collectors/enroll/attested` over HTTPS (verified against `root.pem`) with the projected SA token, CSR, and pod metadata (from Downward API: pod name, pod UID, namespace, node name).
3. `web-ng` / `core` verifies the JWT by calling the in-cluster Kubernetes `authentication.k8s.io/v1` `TokenReview` API (using core's narrow RBAC permission `create` on `tokenreviews` -- NOT Secret read access!).
4. Core checks the authenticated `system:serviceaccount:<namespace>:<sa>` against a chart-rendered allowlist (`collector-attestation-policy.yaml` ConfigMap) mapping each ServiceAccount to its exact allowed `collector_type` and release namespace.
5. Core looks up or atomically creates the logical `CollectorPackage` + `ManagedComponent` (with `deployment_mode: :kubernetes`, `attestation_mode: :kubernetes_sa`).
   - If the `ManagedComponent` is `blocked` (revoked), enrollment is **rejected with `403 collector_revoked`** -- even if Kubernetes restarts the pod or scales the Deployment up!
   - If the `CollectorInstance` (`pod_uid`) was individually revoked, enrollment for that same `pod_uid` is rejected with `403 instance_revoked`.
6. Core signs a short-lived PKIX client certificate (default TTL **24 hours**, configurable `1h`-`168h`), records `ComponentCertificate` + `CollectorInstance`, attaches the canonical least-privilege NATS subject permissions for `collector_type` (identical to the permissions previously in `_nats_static_users.tpl`), and returns the signed leaf cert + chain.
7. A lightweight renewal sidecar (or built-in `srctl collector renew` native sidecar `restartPolicy: Always` initContainer in Kubernetes 1.29+) renews the certificate at 2/3 lifetime (`POST /api/collectors/renew` authenticated via mTLS with the current valid certificate + fresh projected SA token, generating a new keypair and atomically swapping the cert/key in the memory `emptyDir`, triggering collector TLS reload or SIGHUP).

**Alternatives considered**:
- *In-cluster DaemonSet `serviceradar-agent` managing collector pods*: Rejected. Requires privileged host-level mounts into container filesystems across arbitrary container runtimes and mixes node-level agents with namespaced pod lifecycles.
- *External cert-manager / SPIRE dependency*: Rejected. Adds heavy cluster operator dependencies and duplicates `ComponentCertificateAuthority` revocation semantics; `TokenReview` works on every Kubernetes cluster out of the box (k3s, EKS, GKE, AKS, vanilla kubeadm) with zero CRDs.
- *Storing per-collector certs in Kubernetes Secrets via an operator*: Rejected. Keeps private keys persisted in etcd and shared across replicas.

### Decision 3: Single-source least-privilege NATS permissions per collector type

Today, in-cluster collector NATS permissions live in `helm/serviceradar/templates/_nats_static_users.tpl`, while edge collector NATS permissions live in `ServiceRadar.Edge.ManagedComponentNatsPermissions` (Elixir). Those two tables drift whenever a collector adds a subject (e.g. `arancini.updates`, `flows.raw.*`, `gnmi.telemetry.*`).

- Consolidate **collector** NATS permission profiles into `ServiceRadar.Edge.ManagedComponentNatsPermissions` keyed by `collector_type` (with deployment-specific parameters like JetStream stream/bucket names passed via core runtime config, never hardcoded per pod).
- Remove enrolled collector identities (`serviceradar-flow-collector`, `serviceradar-log-collector`, `serviceradar-trapd`, `serviceradar-bmp-collector`, `serviceradar-gnmi-collector`, `serviceradar-k8s-inventory`, `serviceradar-trivy-sidecar`) from `_nats_static_users.tpl` once `collectors.enrollment.mode: enrolled` (the new default) is active.
- Keep `_nats_static_users.tpl` strictly for core platform infrastructure identities (`core`, `web-ng`, `agent-gateway`, `datasvc`, `telemetry-writer`, `tools`, `vantage`, `media-worker`, and configured add-on consumers).
- Because `ManagedCertificateAuthorization` already computes live grant hashes and reconnects sessions when effective permissions change (Decision 7a of `add-managed-component-certificates`), upgrading `core` automatically converges every enrolled collector's NATS permissions on upgrade without re-enrolling pods.

### Decision 4: Enable `nats.certificateAuthorization.enabled: true` by default

With `add-zero-touch-hub-certificate-authorization` handling automatic adoption of core infrastructure certs and signing key provisioning, turning `nats.certificateAuthorization.enabled: true` on by default eliminates the gap where revoking a collector updates PostgreSQL while NATS continues accepting the revoked certificate.

- Fresh Helm installs start with `nats.certificateAuthorization.enabled: true` and `collectors.enrollment.mode: enrolled`.
- Core's readiness/startup sequence ensures the NATS auth callout responder and `POST /api/collectors/enroll/attested` are ready before collector initContainers finish their bounded retry loop (initContainers retry with jittered exponential backoff until `core`/`web-ng` answers, so `helm install` converges cleanly from cold start with zero manual ordering!).
- Note on bootstrap ordering (no circular dependency):
  - `nats` + `cnpg` + `core` + `web-ng` start first using core infrastructure certificates (auto-adopted by `ChartIdentityInventory`).
  - Collector pods (`flow-collector`, `log-collector`, `trapd`, `bmp-collector`, `gnmi-collector`, `k8s-inventory`, `trivy-sidecar`) depend ONLY on `web-ng`/`core` enrollment API and `nats` -- core does NOT depend on any collector to start! Therefore there is **zero circular dependency**.

### Decision 5: Docker Compose enrollment parity

In `docker-compose.yml`:
- `cert-generator` (or a `collector-bootstrap` init step talking to `web-ng` with an internal bootstrap secret) generates one scoped, time-bounded enrollment token per enabled Compose collector service (persisted only in an ephemeral bootstrap volume, wiped after first enrollment).
- Each Compose collector service runs `srctl collector enroll --mode token` on first start if its private volume has no valid certificate, writing a locally generated keypair + enrolled certificate into its own service-scoped volume and renewing automatically via mTLS before expiry.
- Each Compose collector appears in `/admin/collectors` with `deployment_mode: :docker_compose` and supports the exact same Rotate, Revoke, and Re-enroll actions.

### Decision 6: Unified API-first collector management & UI convergence

Following the repository's API-first rule:
- All collector inventory, instance inspection, rotation, revocation, and re-enrollment operations live in a shared domain service (`ServiceRadar.Edge.CollectorFleet`) behind authenticated, RBAC-protected (`settings.edge.manage`) HTTP/JSON endpoints under `/api/admin/collectors*`.
- Narrow-scoped CLI operations (`srctl collector list|show|rotate|revoke|reenroll`) are explicitly registered in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive and negative route tests (keeping destructive cluster-wide revoke / re-enroll gated appropriately).
- `/admin/collectors` (`Data Collectors`) becomes the single pane of glass for ALL collectors:
  - Unified table showing **Collector Name / ID**, **Type** (`Log Collector`, `Flow Collector`, `SNMP Traps`, `BMP`, `gNMI`, `K8s Inventory`, `Trivy`, `Falcosidekick`), **Mode** (`Kubernetes`, `Docker Compose`, `Edge Host`, `Edge Leaf`), **Placement** (`namespace/workload` or `Edge Site`), **Instances** (`3/3 connected`, clickable to inspect per-pod fingerprints, node, expiry, and single-instance Revoke), **Auth / Cert Status** (`Active`, `Rotating`, `Expiring Soon`, `Revoked`), and **Actions** (`View`, `Rotate`, `Revoke`, `Re-enroll`).
  - Filters for `Deployment Mode`, `Collector Type`, and `Status`.
  - The bottom credentials section unifies active **Certificate Authorization Grants** (observed/issued PKIX fingerprints + NATS grant status) alongside any legacy **NATS User JWT Credentials**, eliminating the misleading "No credentials issued yet" banner when collectors are actively authenticated via certificates.
  - `/admin/service-certificates` continues to manage core infrastructure certificates, NATS leaves, and low-level certificate audit/fingerprint operations, linking directly to `/admin/collectors` for collector components rather than duplicating them as opaque `nats-client` rows.

### Decision 7: Live session health from broker observation (no direct-to-DB collector heartbeats)

Consistent with the architectural rule that collectors must not write directly to CNPG:
- `ServiceRadar.NATS.ManagedCertificateAuthorization` already polls `$SYS.REQ.SERVER.*.CONNZ` every ~10 seconds across the NATS cluster to verify presented certificates (`cert_sha256`) and active grants.
- Extend that existing observer to publish lightweight connection-presence updates (in-memory ETS + periodic batched update to `CollectorInstance.last_seen_at` / `connected` status in `core-elx` and PubSub broadcast to `CollectorPubSub`).
- Result: `/admin/collectors` shows real broker-verified connectivity (`3/3 connected` vs `2/3 connected`) within ~10 seconds of a pod starting, disconnecting, or being kicked -- with zero extra network load or DB writes from collector pods!

## Risks / Trade-offs

- **Cold-start ordering on `helm install` (`core`/`web-ng` must answer before collectors become Ready)** -> Mitigation: Collector enrollment initContainer uses jittered exponential backoff with a generous startup budget (e.g., up to 5 minutes) and exposes clear stderr logs naming the wait reason (`waiting for core enrollment endpoint` / `collector_revoked`). Core and web-ng never depend on collectors to start, so cold start converges deterministically.
- **Short-lived cert renewal failure if `core`/`web-ng` is briefly down** -> Mitigation: Default 24h certificate lifetime with renewal starting at 2/3 lifetime (16h) provides an 8-hour maintenance window for control-plane upgrades or outages before any active collector certificate expires.
- **Collector binary TLS reload support** -> Mitigation: Audit each collector binary (`flow-collector`, `log-collector`, `trapd`, `bmp-collector`, `gnmi-collector`, `k8s-inventory`, `trivy-sidecar`) for dynamic NATS client cert reload on file change or SIGHUP; for any binary that cannot yet hot-reload TLS credentials in-process, the renewal sidecar writes the new cert atomically and signals graceful reconnect/restart (drain retry queue on SIGTERM, which `flow-collector` and `bmp-collector` already implement) with `RollingUpdate` / multi-replica `maxUnavailable: 0`.
- **Kubernetes `TokenReview` RBAC on Core** -> Mitigation: Grant `core` ServiceAccount a minimal `ClusterRole` with ONLY `apiGroups: ["authentication.k8s.io"], resources: ["tokenreviews"], verbs: ["create"]` (standard least-privilege Kubernetes pattern, zero Secret/Pod/ConfigMap read permissions).
- **Backwards compatibility for external / custom Helm values** -> Mitigation: Keep `collectors.enrollment.mode: legacy_static` available as an explicit opt-out for one release cycle with a Helm deprecation warning, and remove it in the subsequent release after migration verification.

## Migration Plan

1. **Release N (Phase 1 -- Control Plane & API)**: Ship schema (`CollectorInstance`, `CollectorPackage` deployment/attestation attributes, `ManagedComponent` relaxed `host_agent_id` for attested modes), `KubernetesTokenReviewer`, attested enrollment + renewal endpoints, `CollectorFleet` domain service, `srctl collector enroll --mode kubernetes|token`, and unified `/admin/collectors` UI. Existing static-cert collectors continue working untouched.
2. **Release N or N+1 (Phase 2 -- Helm & Compose Cutover)**:
   - Default `nats.certificateAuthorization.enabled: true` and `collectors.enrollment.mode: enrolled` in `helm/serviceradar/values.yaml`.
   - Update collector Helm templates (`flow-collector`, `log-collector`, `trapd`, `bmp-collector`, `gnmi-collector`, `k8s-inventory`, `trivy-sidecar`) to mount public `root.pem` + `emptyDir` (`medium: Memory`) + projected SA token + `srctl` enrollment initContainer & renewal sidecar.
   - Remove enrolled collector keypairs from `serviceradar-runtime-certs` and `_nats_static_users.tpl` when `collectors.enrollment.mode == "enrolled"`.
   - Update `docker-compose.yml` collectors to bootstrap-token enrollment.
3. **Verification on `demo` cluster**:
   - Upgrade `demo` via Helm/ArgoCD and verify all running cluster collectors automatically appear in `/admin/collectors` with accurate replica counts and live `CONNZ` session status.
   - Test single-instance revocation (revoke 1 of 3 `bmp-collector` pods -> verify only that pod is kicked from NATS within <60s and the other 2 keep streaming).
   - Test deployment-wide revocation (revoke `flow-collector` -> verify active pod is kicked within <60s AND deleting/restarting the pod fails enrollment with `collector_revoked` until operator clicks **Re-enroll**).
   - Test scheduled certificate rotation (verify seamless swap without data loss).
4. **Rollback**: Set `collectors.enrollment.mode: legacy_static` in Helm values to revert collector pods to static Secret mounts while keeping control-plane records intact.

## Open Questions

1. **Certificate TTL default for attested cluster collectors**: 24 hours (renew at 16h, 8h outage buffer) vs 72 hours (renew at 48h, 24h outage buffer)? Proposed default: 24 hours, configurable via Helm `collectors.enrollment.certificateTtl`.
2. **Renewal container pattern in Kubernetes**: Prefer Kubernetes native sidecar (`initContainers` with `restartPolicy: Always`, supported on K8s >= 1.29) or embedded renewal inside each collector binary? Proposed: start with a tiny shared `srctl collector renew` native sidecar (uniform across Rust and Go collectors immediately) while allowing binaries to adopt in-process renewal incrementally.
3. **Scope of `k8s-inventory` and `trivy-sidecar`**: Should both `serviceradar-k8s-inventory` and `serviceradar-trivy-sidecar` enroll as collectors in `/admin/collectors` alongside `log-collector`, `flow-collector`, `trapd`, `bmp-collector`, and `gnmi-collector`? Proposed: yes -- every NATS-publishing telemetry/security collector in the cluster enrolls uniformly.

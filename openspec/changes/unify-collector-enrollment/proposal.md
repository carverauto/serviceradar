# Change: Unify collector enrollment, inventory, and enforced revocation across cluster and edge deployments

## Why

Today ServiceRadar treats edge collectors and in-cluster collectors as two completely separate worlds:

- **Edge / leaf collectors** enroll through `CollectorPackage` and `ManagedComponent`, appear in `/admin/collectors` (`Data Collectors`), receive per-collector certificates, and can be rotated or revoked individually.
- **In-cluster collectors** (Kubernetes Helm deployments and Docker Compose services: `serviceradar-log-collector`, `serviceradar-flow-collector`, `serviceradar-trapd`, `serviceradar-bmp-collector`, `serviceradar-gnmi-collector`, `serviceradar-k8s-inventory`, and `serviceradar-trivy-sidecar`) bypass enrollment altogether. Helm's `cert-generator-job` mints one shared long-lived static keypair per collector class inside `serviceradar-runtime-certs` and mounts it into every replica pod.

This split creates four concrete operational and security problems:

1. **Zero inventory visibility**: `/admin/collectors` only lists manually created edge packages. A cluster running 10+ live collector pods across 6 collector services can display a single edge package and "No credentials issued yet." Operators must drop to `kubectl` or `docker ps` to learn what collectors are actually deployed and ingesting telemetry.
2. **No per-collector or per-replica revocation by default**: `nats.certificateAuthorization.enabled` defaults to `false`, so NATS `verify_and_map` accepts any certificate signed by `root.pem` until expiry. Even when `ChartIdentityInventory` auto-adopts static certs, they are recorded as opaque `component_type = "nats-client"` rows in Service Certificates (not Data Collectors), and every replica of a Deployment shares one identical keypair and identity.
3. **Host-agent coupling blocks cluster enrollment**: `ManagedComponent.enroll` requires a `host_agent_id` for collector component types, making it impossible for Kubernetes or Docker Compose collector workloads (which do not run a host `serviceradar-agent`) to enroll as first-class managed collectors.
4. **Incomplete collector type coverage**: `CollectorPackage`, `NatsCredential`, and `CollectorLive.Index` do not yet cover the full collector fleet (`bmp`, `gnmi`, `k8s_inventory`, `trivy_sidecar`) or distinguish active certificate-auth grants from legacy NATS user JWT credentials.

## What Changes

- **One collector enrollment model for every runtime**: Extend `CollectorPackage`, `ManagedComponent`, and `ComponentCertificateAuthority` so Kubernetes cluster collectors, Docker Compose collectors, standalone host collectors, and edge-site leaf collectors all enroll through the same lifecycle and appear in `/admin/collectors` and `/api/admin/collectors` with explicit `deployment_mode` (`kubernetes`, `docker_compose`, `edge_host`, `edge_leaf`) and `attestation_mode` (`kubernetes_sa`, `bootstrap_token`, `host_agent`, `enrollment_token`).
- **Per-instance / per-replica identities without shared Secret private keys**: Add a `CollectorInstance` resource (and per-instance certificate binding under a parent `CollectorPackage` / `ManagedComponent`) so each pod or container generates its own private key in pod-local memory (`emptyDir` `medium: Memory`) or container-local storage and enrolls an individual short-lived PKIX client certificate via CSR. Private keys for enrolled collectors are never stored in Kubernetes Secrets or shared across replicas.
- **Zero-touch Kubernetes workload attestation (`TokenReview`)**: Add an attested enrollment and renewal API (`POST /api/collectors/enroll/attested` and `POST /api/collectors/renew`) that verifies Kubernetes Projected ServiceAccount Tokens (`aud: serviceradar-collector-enrollment`) via the Kubernetes `TokenReview` API against an explicit ServiceAccount-to-collector-type policy, replacing static mounted collector keypairs with automatic pod-startup enrollment and background renewal.
- **Bootstrap-token enrollment for Docker Compose**: Replace static mounted collector certs in `docker-compose.yml` with scoped bootstrap enrollment tokens exchanged at startup for per-instance locally generated keypairs and enrolled certificates.
- **Enforced revocation by default**: **BREAKING** for Helm installs that rely on un-adopted or unmanaged static collector certs: enable `nats.certificateAuthorization.enabled: true` by default (building on `add-zero-touch-hub-certificate-authorization` for core platform identities), remove enrolled collector private keys from `serviceradar-runtime-certs` and static collector entries from `templates/_nats_static_users.tpl`, and enforce both collector-wide kill switches (blocking active sessions and new `TokenReview` / CSR enrollments until explicit re-enrollment) and single-instance revocation (kicking one compromised pod immediately without disrupting sibling replicas).
- **API-first unified Data Collectors surface**: Expose full collector inventory, live broker session state (observed from NATS `CONNZ`), per-instance health/expiry, and Rotate / Revoke / Re-enroll actions through `/api/admin/collectors*` (RBAC `settings.edge.manage`, plus narrow-scope definitions where applicable) and update `/admin/collectors` (`CollectorLive.Index`) to display all enrolled collectors across cluster and edge modes, including `bmp`, `gnmi`, `k8s_inventory`, and `trivy_sidecar`, and unified certificate-grant visibility.

## Impact

- **Affected specs**:
  - New capability: `unified-collector-enrollment`
  - Composes with existing/pending specs: `edge-onboarding`, `component-certificate-lifecycle` (`add-managed-component-certificates`), `hub-certificate-authorization` (`add-zero-touch-hub-certificate-authorization`), and `gnmi-collector` (`add-gnmi-collector`).
- **Affected code**:
  - `elixir/serviceradar_core/lib/serviceradar/edge/` (`CollectorPackage`, `ManagedComponent`, new `CollectorInstance`, `ComponentCertificateAuthority`, `ManagedComponentNatsPermissions`, new `KubernetesTokenReviewer`, `ChartIdentityInventory`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/` (`CollectorController`, new attested enrollment/renewal endpoints, `NarrowScopes`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/admin/collector_live/` (`Index`, `Page`, `Dialogs`)
  - `go/cmd/cli/` / `srctl` (`srctl collector enroll --attested` / renewal daemon or sidecar mode)
  - `helm/serviceradar/` (`values.yaml`, `templates/flow-collector.yaml`, `templates/log-collector.yaml`, `templates/trapd.yaml`, `templates/bmp-collector.yaml`, `templates/gnmi-collector.yaml`, `templates/k8s-inventory.yaml`, `templates/trivy-sidecar.yaml`, `templates/cert-generator-job.yaml`, `templates/_nats_static_users.tpl`, `templates/core-rbac.yaml`)
  - `docker-compose.yml` and `docker/compose/` collector startup scripts
- **Migration / breaking impact**:
  - Existing Helm clusters upgrading to this change transition automatically: core infrastructure identities remain covered by zero-touch `ChartIdentityInventory` adoption while collector pods roll over to `TokenReview`-attested enrollment.
  - A temporary Helm escape hatch (`collectors.enrollment.mode: legacy_static`) is provided for one minor release cycle for custom external setups before static collector keys are retired.

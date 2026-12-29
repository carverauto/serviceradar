## 1. Domain Model & Certificate Authority
- [ ] 1.1 Extend `ServiceRadar.Edge.CollectorPackage` with `deployment_mode` (`:kubernetes`, `:docker_compose`, `:edge_host`, `:edge_leaf`), `attestation_mode` (`:kubernetes_sa`, `:bootstrap_token`, `:host_agent`, `:enrollment_token`), `workload_identity` (deterministic unique key for cluster/compose collectors), and full `collector_type` catalog (`:log_collector`, `:flowgger`, `:otel`, `:flow_collector`, `:netflow`, `:sflow`, `:trapd`, `:bmp`, `:gnmi`, `:k8s_inventory`, `:trivy_sidecar`, `:falcosidekick`).
- [ ] 1.2 Relax `ServiceRadar.Edge.ManagedComponent` `:enroll` validation so `host_agent_id` is required only when `attestation_mode == :host_agent`, and add `attestation_mode` + `collector_id` binding for cluster/compose collectors.
- [ ] 1.3 Add `ServiceRadar.Edge.CollectorInstance` Ash resource (`platform.collector_instances`) with Ash codegen migration tracking `instance_id`, `workload_name`, `node_name`, `image_digest`, `generation`, `current_certificate_fingerprint`, `certificate_expires_at`, `status`, `last_enrolled_at`, `last_renewed_at`, and `last_seen_at`.
- [ ] 1.4 Extend `ServiceRadar.Edge.ComponentCertificate` to record optional `instance_id` so single-instance revocation targets one replica's fingerprint without blocking the logical collector or sibling replicas.
- [ ] 1.5 Consolidate canonical least-privilege NATS publish/subscribe permission profiles for all collector types into `ServiceRadar.Edge.ManagedComponentNatsPermissions` (single source of truth shared by cluster, Compose, and edge collectors).
- [ ] 1.6 Implement `ServiceRadar.Edge.CollectorFleet` shared domain service covering listing, filtering, instance details, collector-wide revoke/rotate/re-enroll, and single-instance revoke.
- [ ] 1.7 Add unit and database integration tests for `CollectorPackage`, `CollectorInstance`, `ManagedComponent`, `CollectorFleet`, and single-instance vs collector-wide revocation fencing.

## 2. Attested Enrollment, Renewal & Broker Observation
- [ ] 2.1 Implement `ServiceRadar.Edge.KubernetesTokenReviewer` calling `authentication.k8s.io/v1` `TokenReview` and validating `(namespace, service_account) -> collector_type` against the mounted attestation policy ConfigMap.
- [ ] 2.2 Implement `POST /api/collectors/enroll/attested` (supporting Kubernetes `TokenReview` and Docker Compose scoped bootstrap tokens) with CSR validation, generation/block enforcement (`403 collector_revoked` / `403 instance_revoked`), short-lived PKIX issuance, and idempotent logical collector upsert.
- [ ] 2.3 Implement `POST /api/collectors/renew` (mTLS-authenticated with current valid instance certificate + fresh attestation token when available) issuing a successor certificate in the current generation and rejecting revoked components/instances.
- [ ] 2.4 Extend `ServiceRadar.NATS.ManagedCertificateAuthorization` `CONNZ` polling to correlate presented `cert_sha256` fingerprints with `CollectorInstance`, updating live connection status (`last_seen_at`, `connected`) and broadcasting `CollectorPubSub` updates.
- [ ] 2.5 Verify targeted `$SYS.REQ.SERVER.*.KICK` terminates revoked single-instance and collector-wide sessions within 60 seconds without disconnecting unrelated collectors or sibling replicas.
- [ ] 2.6 Add tests for `TokenReview` attestation (valid, wrong audience, unmapped ServiceAccount, wrong namespace, revoked collector, revoked instance) and renewal rejection on revocation.

## 3. API-First Admin Surface & Unified UI
- [ ] 3.1 Extend `/api/admin/collectors` endpoints (`GET /api/admin/collectors`, `GET /api/admin/collectors/:id`, `GET /api/admin/collectors/:id/instances`, `POST /api/admin/collectors/:id/rotate`, `POST /api/admin/collectors/:id/revoke`, `POST /api/admin/collectors/:id/reenroll`, `POST /api/admin/collectors/:id/instances/:instance_id/revoke`) backed by `CollectorFleet` and RBAC `settings.edge.manage`.
- [ ] 3.2 Register CLI-facing collector admin routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive and negative scope coverage tests.
- [ ] 3.3 Update `/admin/collectors` (`CollectorLive.Index`, `Page`, `Dialogs`) to display all enrolled collectors across `Kubernetes`, `Docker Compose`, `Edge Host`, and `Edge Leaf` modes, with filters for deployment mode, collector type (full catalog), and live status.
- [ ] 3.4 Add per-instance drawer/modal view in `/admin/collectors` showing each pod/container replica's name, node, live NATS connection state, certificate fingerprint/expiry, and single-instance **Revoke** action alongside logical **Rotate**, **Revoke**, and **Re-enroll** actions.
- [ ] 3.5 Replace the legacy-only `NATS Credentials` panel on `/admin/collectors` with unified **Active Certificate Grants & NATS Credentials** visibility so certificate-authenticated collectors do not show "No credentials issued yet."
- [ ] 3.6 Add LiveView and controller tests covering unified collector display, mode/type filtering, RBAC enforcement, and single-instance vs collector-wide revocation UI flows.

## 4. Enrollment CLI (`srctl`) & Collector Reload Support
- [ ] 4.1 Add `srctl collector enroll --mode kubernetes` (reading projected SA token + Downward API metadata, generating local keypair + CSR into target directory, retrying with jittered exponential backoff until control plane is ready, failing fast on `403 collector_revoked`).
- [ ] 4.2 Add `srctl collector enroll --mode token` for Docker Compose bootstrap-token enrollment into a service-private volume.
- [ ] 4.3 Add `srctl collector renew` sidecar/daemon mode renewing certificates at 2/3 lifetime with atomic file swap and optional reload signaling.
- [ ] 4.4 Audit and ensure clean TLS credential reload or graceful reconnect on cert rotation across `log-collector`, `flow-collector`, `trapd`, `bmp-collector`, `gnmi-collector`, `k8s-inventory`, and `trivy-sidecar`.

## 5. Helm Chart & Docker Compose Cutover
- [ ] 5.1 Add minimal `ClusterRole` / `ClusterRoleBinding` granting `serviceradar-core` `create` on `authentication.k8s.io/v1` `tokenreviews` and render the `serviceradar-collector-attestation-policy` ConfigMap mapping each enabled collector `ServiceAccount` to its `collector_type`.
- [ ] 5.2 Set `nats.certificateAuthorization.enabled: true` and `collectors.enrollment.mode: enrolled` as defaults in `helm/serviceradar/values.yaml` (preserving `legacy_static` opt-out with deprecation warning for one release cycle).
- [ ] 5.3 Update collector Helm templates (`flow-collector`, `log-collector`, `trapd`, `bmp-collector`, `gnmi-collector`, `k8s-inventory`, `trivy-sidecar`) to mount public `root.pem`, projected SA token (`aud: serviceradar-collector-enrollment`), memory-backed `emptyDir` cert volume, `srctl collector enroll` initContainer, and `srctl collector renew` native sidecar.
- [ ] 5.4 When `collectors.enrollment.mode == "enrolled"`, stop minting/mounting static collector private keys in `cert-generator-job` / `serviceradar-runtime-certs` and exclude enrolled collector subjects from `_nats_static_users.tpl`.
- [ ] 5.5 Update `docker-compose.yml` collector services to use bootstrap-token enrollment instead of static shared certificate mounts.
- [ ] 5.6 Add Helm unit tests (`helm/serviceradar/tests/`) verifying `TokenReview` RBAC, attestation policy rendering, absence of static collector private keys in `enrolled` mode, and `legacy_static` compatibility mode.

## 6. End-to-End Verification & Documentation
- [ ] 6.1 Roll out to `demo` cluster and verify every deployed Kubernetes collector automatically appears in `/admin/collectors` with accurate replica counts and live `CONNZ` connection status.
- [ ] 6.2 Verify single-instance revocation on a multi-replica collector (`bmp-collector` or `log-collector`): revoked pod is kicked from NATS within 60 seconds while sibling replicas continue streaming uninterrupted.
- [ ] 6.3 Verify collector-wide revocation (`flow-collector`): active pod is kicked within 60 seconds, newly restarted pod fails enrollment with `403 collector_revoked`, and clicking **Re-enroll** restores enrollment under `generation + 1` while old certificates remain rejected.
- [ ] 6.4 Update `docs/managed-component-certificates.md` and `docs/docs/` collector/edge onboarding documentation to describe unified cluster, Compose, and edge enrollment.

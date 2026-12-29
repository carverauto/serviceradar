## ADDED Requirements

### Requirement: Unified Collector Inventory Across Deployment Modes
The system SHALL enroll and track every telemetry and security collector deployed in Kubernetes, Docker Compose, standalone edge hosts, and edge-site leaf deployments under one unified collector registry exposed by `/api/admin/collectors` and `/admin/collectors`.
Each enrolled collector record SHALL include its `collector_type`, `deployment_mode` (`kubernetes`, `docker_compose`, `edge_host`, or `edge_leaf`), `attestation_mode`, placement metadata, certificate generation, active instance count, and live broker connectivity state.
The supported collector catalog SHALL include `log_collector` (`flowgger`, `otel`), `flow_collector` (`netflow`, `sflow`), `trapd`, `bmp`, `gnmi`, `k8s_inventory`, `trivy_sidecar`, and `falcosidekick`.

#### Scenario: In-cluster Kubernetes collectors appear automatically in Data Collectors
- **GIVEN** a ServiceRadar Kubernetes installation with `flow-collector`, `log-collector`, `trapd`, and `bmp-collector` enabled
- **WHEN** the collector pods complete startup enrollment
- **THEN** each deployed collector SHALL appear in `GET /api/admin/collectors` and `/admin/collectors` with `deployment_mode: "kubernetes"`
- **AND** operators SHALL NOT need to query Kubernetes directly to inventory active cluster collectors

#### Scenario: Cluster and edge collectors share one unified view with mode filtering
- **GIVEN** a deployment with both Kubernetes cluster collectors and an edge-site leaf collector enrolled
- **WHEN** an authorized operator lists collectors via `GET /api/admin/collectors` or `/admin/collectors`
- **THEN** both cluster and edge collectors SHALL appear in the unified collector inventory
- **AND** operators SHALL be able to filter collectors by `deployment_mode`, `collector_type`, and operational status

### Requirement: Workload-Attested Zero-Touch Kubernetes Collector Enrollment
The system SHALL support zero-touch Kubernetes collector enrollment using Kubernetes Projected ServiceAccount Tokens verified through the Kubernetes `TokenReview` API without requiring a host `serviceradar-agent` or static collector private keys in Kubernetes Secrets.
Core SHALL validate the token audience, namespace, and `ServiceAccount` against an explicit chart-configured mapping to the requested `collector_type` before signing a short-lived PKIX client certificate from a pod-submitted CSR.

#### Scenario: Authorized collector pod enrolls via projected ServiceAccount token
- **GIVEN** a `serviceradar-flow-collector` pod presents a valid projected ServiceAccount token with audience `serviceradar-collector-enrollment` and a CSR for a locally generated keypair
- **WHEN** the pod calls `POST /api/collectors/enroll/attested`
- **THEN** Core SHALL validate the token via Kubernetes `TokenReview` and verify that `serviceradar-flow-collector` is authorized for `flow_collector`
- **AND** Core SHALL create or bind the logical `CollectorPackage` and `ManagedComponent` without requiring `host_agent_id`
- **AND** Core SHALL sign and return a short-lived PKIX client certificate bound to that pod's `CollectorInstance`

#### Scenario: Unmapped or spoofed ServiceAccount is rejected
- **GIVEN** a workload presents a valid Kubernetes token for a `ServiceAccount` not authorized for `bmp` in the attestation policy
- **WHEN** the workload calls `POST /api/collectors/enroll/attested` requesting `collector_type: "bmp"`
- **THEN** Core SHALL reject the request with `403 Forbidden`
- **AND** no `CollectorInstance` or certificate SHALL be issued

#### Scenario: Private keys for enrolled Kubernetes collectors remain pod-local
- **GIVEN** a Helm deployment using the default `collectors.enrollment.mode: enrolled`
- **WHEN** collector pods start and enroll
- **THEN** each pod SHALL generate its private key inside a pod-local memory-backed volume (`emptyDir` with `medium: Memory`)
- **AND** `serviceradar-runtime-certs` SHALL NOT contain static private keys for enrolled collector types

### Requirement: Per-Instance Replica Identity and Automatic Renewal
The system SHALL assign a distinct `CollectorInstance` record and unique PKIX certificate fingerprint to each replica pod or container belonging to a logical collector, and SHALL support mTLS-authenticated certificate renewal before expiry.

#### Scenario: Multi-replica deployment registers distinct per-pod instances
- **GIVEN** `serviceradar-log-collector` runs with 3 replicas in Kubernetes
- **WHEN** all 3 pods complete startup enrollment
- **THEN** `/admin/collectors` and `GET /api/admin/collectors/:id/instances` SHALL show 1 logical `log_collector` entry with 3 distinct `CollectorInstance` records
- **AND** each replica SHALL hold a unique certificate fingerprint and private key

#### Scenario: Active collector instance renews certificate before expiry
- **GIVEN** an enrolled, non-revoked collector instance whose certificate has reached two-thirds of its lifetime
- **WHEN** the instance presents a new CSR to `POST /api/collectors/renew` authenticated with its current valid certificate
- **THEN** Core SHALL issue a successor certificate in the same component generation
- **AND** the instance SHALL swap credentials atomically without losing its logical collector identity

### Requirement: Default Broker-Enforced Revocation at Collector and Instance Granularity
The system SHALL enable NATS certificate authorization (`nats.certificateAuthorization.enabled: true`) by default on Helm installs and SHALL enforce both collector-wide and single-instance revocation at the NATS broker and enrollment endpoints.
Revocation SHALL terminate active broker sessions via targeted system-account `KICK` within 60 seconds and SHALL prevent revoked collectors or instances from reconnecting, renewing, or re-enrolling until an explicit operator re-enrollment advances the component generation.

#### Scenario: Single-instance revocation kicks one replica without disrupting siblings
- **GIVEN** a 3-replica `bmp` collector with 3 connected `CollectorInstance` sessions on NATS
- **WHEN** an operator calls `POST /api/admin/collectors/:id/instances/:instance_id/revoke` for one replica
- **THEN** Core SHALL revoke only that instance's certificate fingerprint and issue a targeted NATS `KICK` for its session within 60 seconds
- **AND** the other 2 replicas SHALL remain connected and continue ingesting BMP updates uninterrupted
- **AND** renewal or re-attestation using the revoked `instance_id` SHALL be rejected with `403 Forbidden`

#### Scenario: Collector-wide revocation blocks active pods and new pod restarts until re-enrollment
- **GIVEN** an active Kubernetes `flow_collector` enrollment
- **WHEN** an operator revokes the collector via `POST /api/admin/collectors/:id/revoke`
- **THEN** Core SHALL mark the collector and its `ManagedComponent` blocked, revoke all active instance fingerprints, and kick all active NATS sessions for that collector within 60 seconds
- **AND** any newly started `flow-collector` pod presenting a valid Kubernetes `TokenReview` token SHALL be rejected with `403 collector_revoked`
- **AND** new pods SHALL only be permitted to enroll after an operator explicitly calls `POST /api/admin/collectors/:id/reenroll` to advance the component generation

#### Scenario: Old certificates remain rejected after re-enrollment
- **GIVEN** a collector that was revoked in generation 1 and later re-enrolled in generation 2
- **WHEN** a client attempts to connect to NATS or call `POST /api/collectors/renew` with a certificate from generation 1
- **THEN** NATS authorization callout and Core renewal SHALL reject the generation 1 certificate

### Requirement: Docker Compose Collector Enrollment Parity
The system SHALL enroll Docker Compose collector services using scoped bootstrap enrollment tokens exchanged at startup for locally generated per-instance keypairs and enrolled certificates, recording them in the same collector inventory with `deployment_mode: "docker_compose"`.

#### Scenario: Docker Compose collector enrolls on startup
- **GIVEN** a Docker Compose stack starting an enabled `flow-collector` service with a scoped bootstrap token
- **WHEN** the container executes its startup enrollment step
- **THEN** it SHALL generate a container-local keypair, exchange the bootstrap token for a signed PKIX certificate, and appear in `/admin/collectors` with `deployment_mode: "docker_compose"`
- **AND** revoking that collector in `/admin/collectors` SHALL terminate its NATS session and reject reconnection

### Requirement: Broker-Observed Connectivity and Unified Credential Visibility
The system SHALL derive live collector instance connectivity from authenticated NATS broker session observations (`CONNZ` certificate fingerprints) rather than direct collector database writes, and SHALL present active certificate authorization grants alongside any legacy NATS user JWT credentials in `/admin/collectors` and `/api/admin/collectors`.

#### Scenario: Live connected replica count updates from NATS broker observation
- **GIVEN** 3 enrolled `log_collector` instances with active mTLS sessions on NATS
- **WHEN** `ServiceRadar.NATS.ManagedCertificateAuthorization` completes a `CONNZ` observation scan
- **THEN** each matching `CollectorInstance` SHALL reflect connected status and updated `last_seen_at` in `GET /api/admin/collectors/:id/instances` and `/admin/collectors`
- **AND** if one pod disconnects or is kicked, the reported connected count SHALL drop from 3 to 2 on the next scan without requiring collector-side DB writes

#### Scenario: Certificate-authenticated collectors show active grants instead of empty credential state
- **GIVEN** a deployment running in certificate-authorization mode with enrolled cluster collectors and zero legacy NATS user JWT `.creds` records
- **WHEN** an operator views `/admin/collectors`
- **THEN** the credentials section SHALL display the active certificate authorization grants and fingerprints for enrolled collectors
- **AND** the page SHALL NOT display a misleading "No credentials issued yet" empty state while enrolled collectors hold active broker grants

### Requirement: RBAC-Protected API-First Collector Lifecycle Operations
The system SHALL expose all collector inventory, instance inspection, rotation, revocation, and re-enrollment operations through authenticated HTTP/JSON endpoints under `/api/admin/collectors*` enforcing `settings.edge.manage`, and SHALL register narrow-scoped CLI endpoints in `ServiceRadarWebNGWeb.Auth.NarrowScopes`.

#### Scenario: Unauthorized actor cannot inspect or revoke collector instances
- **GIVEN** an authenticated user or token lacking `settings.edge.manage`
- **WHEN** the actor calls `GET /api/admin/collectors/:id/instances` or `POST /api/admin/collectors/:id/instances/:instance_id/revoke`
- **THEN** the API SHALL return `403 Forbidden`
- **AND** no certificate or revocation state SHALL be modified

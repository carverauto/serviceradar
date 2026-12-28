## ADDED Requirements

### Requirement: Least-privilege DSM inventory
The Synology plugin SHALL collect read-only package inventory only for an explicitly configured NAS with verified HTTPS, a supported non-administrator account, platform-managed credentials and an approved agent.

#### Scenario: API listed without usable permissions
- **GIVEN** DSM advertises the package API
- **WHEN** the read returns HTTP success with a DSM permission error
- **THEN** package monitoring remains unavailable and the integration requests no elevation
- **AND** SNMP health and independently selected endpoint checks remain usable

#### Scenario: Shared Web API path
- **WHEN** a guest requests any operation or arguments outside the approved read contract on the same HTTP path
- **THEN** the host refuses the request before sending it or applying credentials
- **AND** no session data or raw provider response reaches the guest

#### Scenario: Restricted view
- **WHEN** the approved v2 package list succeeds but its coverage cannot be established
- **THEN** only valid visible observations may be updated
- **AND** an omission proves neither absence nor recovery and triggers no fallback check
- **AND** unsupported status or version never triggers fallback to a different DSM operation

#### Scenario: Run now and scheduled refresh
- **WHEN** the same package is observed on demand and again on a schedule with a new name or version
- **THEN** one service candidate retains its identity and selection on the canonical NAS
- **AND** another NAS reporting the same package has an independent identity
- **AND** credentials and sessions remain outside the WASM guest and all persisted inventory and check outputs

#### Scenario: Insufficient privileges or unsupported status
- **WHEN** DSM does not authorize package reads or omits runtime state
- **THEN** the affected capability is explicitly unavailable or unknown without elevating access
- **AND** an installed package is never assumed running or reachable

#### Scenario: Incomplete or delayed collection
- **GIVEN** a prior complete inventory with a monitored service
- **WHEN** collection times out, fails authentication, omits a page or replays an older snapshot
- **THEN** the active inventory remains intact and freshness reflects the last successful collection
- **AND** a collector failure cannot cause mass service failures, deletions or recoveries

#### Scenario: Confirmed absence
- **WHEN** a newer complete inventory no longer includes a package
- **THEN** that source marks the candidate absent without deleting the device, operator selections or history
- **AND** its disappearance does not constitute a successful service check

### Requirement: Independent NAS health and service outcomes
The integration SHALL distinguish NAS health, observation freshness, package state and service availability, and offer independently configured SNMPv3 health monitoring.

#### Scenario: NAS monitoring without Web API enrollment
- **WHEN** an operator sets up NAS monitoring without a DSM account
- **THEN** a disabled SNMP profile and template are available for system, disk and RAID health independently of plugin enrollment
- **AND** no polling begins without an enabled profile, authorized target, agent and applicable credential

#### Scenario: Idle or intentionally stopped service
- **WHEN** a file service reports no clients or a package is stopped intentionally without a running-state policy
- **THEN** neither observation alone creates an outage alert

#### Scenario: Running application unavailable
- **GIVEN** DSM reports a selected application running
- **WHEN** its approved endpoint fails the operator's check policy
- **THEN** the service indicates a reachability failure while the reported package state remains running
- **AND** healthy observations resolve only that service's alert according to policy

#### Scenario: Container Manager running
- **GIVEN** Container Manager is running and a containerized application has a selected HTTP check
- **WHEN** the application fails that check
- **THEN** the application and Container Manager retain independent outcomes
- **AND** the check needs no Docker socket access or container inventory

### Requirement: Separately gated optional container discovery
Optional Synology container discovery SHALL remain disabled by default behind an approved read-only source gate and an explicit operator opt-in, keeping DSM package monitoring, SNMPv3 health polling and independent endpoint checks independently usable.

Any approved container source MUST report running and stopped services without granting the agent or WASM plugin a Docker daemon socket, silently adding privileges, changing SPK privileges, opening a new listener or deploying a second agent, and MUST exclude raw inspect payloads, container logs, filesystem paths, arbitrary labels, sessions, credentials, environment variables and commands from the guest, persisted inventory, check outputs and telemetry.

#### Scenario: Container and project APIs advertised but denied
- **GIVEN** a restricted non-administrator DSM account that can read package state
- **AND** DSM advertises `SYNO.Docker.Container` and `SYNO.Docker.Project`
- **WHEN** both container and project list operations return permission denied
- **THEN** optional container discovery remains unavailable without requesting administrator elevation
- **AND** DSM package monitoring, SNMPv3 health polling and independent endpoint checks remain usable
- **AND** no synthetic outage, removal or recovery is produced from the denial

#### Scenario: Explicit opt-in and approved source required
- **GIVEN** an operator enables DSM package discovery or SNMPv3 monitoring for a NAS
- **WHEN** the operator has not explicitly opted into container discovery from an approved read-only source
- **THEN** no container discovery runs and no Docker socket, elevated privilege, new listener, host helper or second agent is enabled
- **AND** evaluating a separately assessed host-side minimal sanitized one-way status snapshot remains a design and feasibility gate rather than authorization to deploy a helper or alter package privileges

#### Scenario: Stable identity across recreation, replica grouping and standalone selection
- **GIVEN** an opted-in approved read-only source observes running and stopped container services on a canonical NAS
- **WHEN** a Compose-managed service container is recreated with a new container ID or runs multiple replicas
- **THEN** the candidate retains one stable identity keyed by NAS, Compose project and service when available, treating container IDs as replaceable instances
- **AND** replicas are grouped and compared only against an explicit operator expectation
- **AND** standalone containers require explicit operator selection and reuse the same inventory, selection, alert, API and credential boundaries

#### Scenario: Separate lifecycle, optional health, reachability and benign stops
- **GIVEN** an opted-in approved read-only container source reports container state alongside an independent endpoint check
- **WHEN** a container has no configured health check, is intentionally stopped without a running-state policy or completes as a successful one-shot job
- **THEN** missing health is recorded as unknown rather than healthy or failed
- **AND** neither an intentional stop nor a successful one-shot completion alone produces an outage alert
- **AND** lifecycle state, optional container health and endpoint reachability remain distinct signals

#### Scenario: Denied, partial or stale container reads and strict redaction
- **GIVEN** a prior complete container inventory with selected services
- **WHEN** a subsequent collection is denied, partial, stale or running-only, or contains forbidden raw inspect, log, path, label, session, credential, environment or command fields
- **THEN** denied, partial, stale or running-only reads never infer service outage, removal or recovery and preserve prior observations with separate freshness
- **AND** forbidden fields never reach the WASM guest, persisted inventory, check outputs or telemetry

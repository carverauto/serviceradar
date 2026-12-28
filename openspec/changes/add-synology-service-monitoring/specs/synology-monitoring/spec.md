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

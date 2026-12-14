## ADDED Requirements

### Requirement: Installed Packages Are Stored As Shared Sets

Core SHALL store each distinct package version once and the packages of a scan as
one immutable set of references to them. Scans with the same packages SHALL share
one set.

#### Scenario: Second host with the same packages

- **GIVEN** a stored scan of a host
- **WHEN** another host reports the same package list
- **THEN** its scan SHALL refer to the existing set
- **AND** no package row SHALL be written

#### Scenario: Change report

- **GIVEN** a host whose current set is stored
- **WHEN** the agent reports added and removed packages
- **THEN** core SHALL store the resulting set and SHALL verify its hash against the agent's
- **AND** a mismatch SHALL request a full list and SHALL NOT change the current set

#### Scenario: Offline host

- **GIVEN** a host that stopped reporting
- **WHEN** a new advisory names one of its packages
- **THEN** the host SHALL be found from its last stored set

### Requirement: Each Package Version Is Checked Once

The matcher SHALL decide an advisory once per distinct package version and SHALL
store the outcome and its evidence as a package verdict. It SHALL NOT repeat the
decision for each host.

#### Scenario: Advisory for a package on many hosts

- **GIVEN** 10,000 hosts have the same package version
- **WHEN** an advisory that affects it becomes current
- **THEN** the matcher SHALL compute one verdict
- **AND** every host that has the package SHALL get its assessment in the same run

#### Scenario: New package version

- **WHEN** a scan contains a package version that core has never seen
- **THEN** the matcher SHALL compute its verdicts before the next periodic run ends

#### Scenario: Verdict that depends on the host

- **GIVEN** an NVD entry applies only together with another product or operating system
- **AND** no distribution, operating system or library source decides for the package
- **WHEN** the verdict is applied to a host
- **THEN** the facts of that host SHALL decide whether it applies

#### Scenario: Contradicting operating system evidence

- **GIVEN** a package of another distribution than the one its host reports
- **WHEN** an affected verdict is applied to that host
- **THEN** the result SHALL be a candidate and SHALL NOT be confirmed

#### Scenario: Failed advisory run

- **WHEN** an advisory feed run fails or is incomplete
- **THEN** no verdict SHALL change and no assessment SHALL resolve because of it

### Requirement: Inventory Storage Is Bounded By Distinct Content

Core SHALL remove package sets, library paths and verdicts that no retained scan
refers to. Storage SHALL NOT grow with repeated scans of unchanged hosts, and
resolved matching evidence SHALL NOT be kept without limit. Every table of this
capability SHALL have a retention rule that a scheduled job applies in bounded
batches.

#### Scenario: Resolved vulnerability

- **GIVEN** an assessment was resolved longer ago than the scan retention
- **WHEN** the retention job has run
- **THEN** the assessment SHALL be removed

#### Scenario: Deleted host

- **WHEN** a host is deleted
- **THEN** its active assessments SHALL be resolved
- **AND** it SHALL no longer count as vulnerable

#### Scenario: Host is upgraded and retention has passed

- **GIVEN** a host replaced its packages and no other host has the old ones
- **WHEN** the retention time of its old scans has passed
- **THEN** the old set, its verdicts and the unused packages SHALL be removed

#### Scenario: Large fleet

- **GIVEN** 10,000 hosts with 2,000 installed packages each
- **WHEN** their inventories are stored
- **THEN** the package sets and their index SHALL take less than 1 GB

### Requirement: Inventory Processing Is Durable

Agents SHALL deliver inventories only as edge records through JetStream. Core
SHALL confirm a record only after its scan is committed, and SHALL write all work
that follows from a scan, an advisory change or a verdict in the transaction that
creates it. Repeating a step SHALL NOT create a second result.

#### Scenario: Core stops after a scan was stored

- **GIVEN** core committed a changed scan and stopped before anything that follows from it ran
- **WHEN** core starts again
- **THEN** the package change events SHALL be published
- **AND** the new packages and the host SHALL be checked

#### Scenario: Record is delivered twice

- **WHEN** JetStream delivers a scan that is already stored
- **THEN** core SHALL confirm it without a second scan, event or finding

#### Scenario: Job stops between hosts

- **GIVEN** a verdict is being applied to 10,000 hosts
- **WHEN** core stops after some of them
- **THEN** the job SHALL continue with the remaining hosts after the restart

#### Scenario: Core is unreachable

- **WHEN** an agent finishes a scan while the gateway, NATS or core is down
- **THEN** the scan SHALL stay in the agent's durable spool and SHALL be delivered later

### Requirement: Application Library Readers Need A Passed Load Test

The readers for application libraries SHALL be on by default only after a load
test with 10,000 hosts, 2,000 packages each and 200,000 distinct packages has
shown that ingest and matching keep up with the default scan cadence.

#### Scenario: Load test has not passed

- **WHEN** the load test has not passed
- **THEN** application library readers SHALL run only where an operator turned them on

## MODIFIED Requirements

### Requirement: Endpoint Vulnerability Assessment Separates Disposition From Lifecycle

Every endpoint package/CVE assessment SHALL have lifecycle, assessment,
disposition, winning authority, applicability reason, source generation and
as-of time, freshness, fixed version where applicable, and supporting/conflicting
evidence as independent fields. Only an active confirmed affected assessment is
actionable.

An assessment SHALL be persisted for a device when it is confirmed there for the
first time. A candidate that was never confirmed SHALL be derived from the device's
package set and the package verdicts and SHALL NOT be stored per device. Evidence
SHALL be stored with the package verdict and not be repeated for each device.

The logical assessment identity SHALL be `(device_uid, package_identity_key,
cve_id)`, where `package_identity_key` is a version-independent namespaced hash
of normalized source scope, package type/manager, namespace/release/ecosystem,
binary/source package, and architecture. The current endpoint-package reference
SHALL remain mutable and SHALL NOT define lifecycle identity.

#### Scenario: Generic distro CPE hit is active candidate evidence

- **GIVEN** a current distro package has an applicable generic CPE hit and no fresh exact distro assertion
- **WHEN** matching completes
- **THEN** lifecycle SHALL be active, assessment SHALL be candidate, and disposition SHALL be unknown or under investigation
- **AND** the evidence SHALL explain why confirmation is unavailable
- **AND** no row SHALL be stored for the device if the assessment was never confirmed

#### Scenario: Confirmed affected package is actionable

- **GIVEN** fresh trusted evidence confirms the current package version is affected
- **WHEN** matching completes
- **THEN** lifecycle SHALL be active, assessment SHALL be confirmed, and disposition SHALL be affected
- **AND** the assessment SHALL be eligible for findings, risk, alerting, and automation

#### Scenario: Fixed or not-affected package is not actionable

- **GIVEN** fresh trusted evidence establishes fixed or not affected for the current package
- **WHEN** matching completes
- **THEN** the prior actionable assessment SHALL no longer be active confirmed affected
- **AND** the reason and fixed version of the transition SHALL remain queryable without contributing findings or risk

#### Scenario: Stale authority degrades to candidate

- **GIVEN** a package was confirmed or suppressed by a distro assertion that has exceeded the authority age
- **WHEN** matching completes without a newer complete generation
- **THEN** the current evidence SHALL be reassessed as candidate
- **AND** stale evidence SHALL remain visible but shall not confirm affected, fixed, or not affected

#### Scenario: Package upgrade preserves assessment identity

- **GIVEN** an assessment exists for a device, logical package, and CVE
- **WHEN** a complete inventory observes another installed version of that same logical package
- **THEN** matching SHALL update the existing assessment and its current endpoint-package reference
- **AND** the assessment UUID and first-seen history SHALL remain unchanged

#### Scenario: Distinct package scopes do not collide

- **GIVEN** two packages differ by provider release, ecosystem, binary/source identity, architecture, or source scope
- **WHEN** their logical package keys are derived
- **THEN** their package identity keys SHALL be distinct
- **AND** nil and blank tuple components SHALL not collapse to the same encoding

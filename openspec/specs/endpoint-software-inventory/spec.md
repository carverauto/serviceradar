# endpoint-software-inventory Specification

## Purpose
Track installed endpoint software packages, canonical package identities, and distro-aware native versions to evaluate applicability and surface verified vulnerability assessments.
## Requirements
### Requirement: Endpoint Distro Identity Is Evidence Based

The system SHALL derive structured package provider and release identity from
canonical PURL qualifiers and endpoint operating-system evidence. It SHALL
preserve package type, namespace, release, binary name/version, source
name/version, architecture, and native version scheme as matcher evidence.

#### Scenario: Qualified Ubuntu PURL establishes release identity

- **GIVEN** an installed package PURL has type `deb`, namespace `ubuntu`, and distro qualifier `noble`
- **AND** any available endpoint operating-system evidence does not conflict
- **WHEN** package identity is normalized
- **THEN** the matcher SHALL recognize an Ubuntu Noble package identity
- **AND** it SHALL retain the binary and source package identities and full dpkg version

#### Scenario: PURL and endpoint operating system conflict

- **GIVEN** a package PURL and endpoint operating-system evidence identify different providers or releases
- **WHEN** package identity is normalized
- **THEN** provider/release identity SHALL be marked conflicting or unknown
- **AND** no negative distro assertion SHALL be applied by silently selecting one source

#### Scenario: Package manager fallback lacks distro authority

- **GIVEN** a package has only `dpkg` manager metadata or a fallback `pkg:deb/debian` coordinate generated without operating-system evidence
- **WHEN** package identity is normalized
- **THEN** it SHALL remain insufficient for an Ubuntu or Debian negative applicability decision
- **AND** generic evidence SHALL remain a candidate unless stronger package provenance exists

#### Scenario: PURL escaping is stable

- **GIVEN** a valid PURL version or qualifier contains encoded plus, epoch colon, tilde, or source-package data
- **WHEN** ServiceRadar parses and canonicalizes it
- **THEN** the decoded identity SHALL equal the original package identity
- **AND** canonicalization SHALL encode each component exactly once

### Requirement: Endpoint Vulnerability Assessment Separates Disposition From Lifecycle

Every endpoint package/CVE assessment SHALL persist lifecycle, assessment,
disposition, winning authority, applicability reason, source generation and
as-of time, freshness, fixed version where applicable, and supporting/conflicting
evidence as independent fields. Only an active confirmed affected assessment is
actionable.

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

#### Scenario: Confirmed affected package is actionable

- **GIVEN** fresh trusted evidence confirms the current package version is affected
- **WHEN** matching completes
- **THEN** lifecycle SHALL be active, assessment SHALL be confirmed, and disposition SHALL be affected
- **AND** the assessment SHALL be eligible for findings, risk, alerting, and automation

#### Scenario: Fixed or not-affected package is not actionable

- **GIVEN** fresh trusted evidence establishes fixed or not affected for the current package
- **WHEN** matching completes
- **THEN** the prior actionable assessment SHALL no longer be active confirmed affected
- **AND** its adjudication evidence SHALL remain queryable without contributing findings or risk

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

### Requirement: Completed Reconciliation Drives Match Lifecycle

Core SHALL change assessments only from a complete answer of the vulnerability
service or from a newer scan. Stable logical identity and first-seen history SHALL
survive candidate, confirmed, resolved, and reactivated transitions. An assessment
SHALL NOT resolve because the service did not answer or could not judge the
package.

#### Scenario: Candidate becomes confirmed

- **GIVEN** an active candidate exists for a current package/CVE
- **WHEN** a newer answer reports the package as affected
- **THEN** the assessment SHALL transition to active confirmed affected
- **AND** it SHALL retain its first-seen history

#### Scenario: Package removal or fixed upgrade resolves

- **GIVEN** an active assessment exists
- **WHEN** a complete newer scan no longer contains the package, or the service judged the new version and reports no finding
- **THEN** the assessment SHALL resolve
- **AND** findings and risk SHALL converge without an agent-side vulnerability scan

#### Scenario: Service does not answer

- **GIVEN** active assessments exist
- **WHEN** the service is not reachable, refuses the key, or the subscription ended
- **THEN** the assessments of package versions that are still installed SHALL stay

#### Scenario: Version replaced while no answer can be expected

- **GIVEN** an active assessment exists for an installed package version
- **AND** no vulnerability service is configured, or the subscription ended
- **WHEN** a newer scan reports another version of the package in place of the assessed one
- **THEN** the assessment SHALL resolve with the reason `package_version_replaced`
- **AND** pages that show vulnerabilities SHALL still say that the packages are not checked or that the results are no longer updated

#### Scenario: Package could not be judged

- **GIVEN** an active assessment exists
- **WHEN** the service answers that it could not judge the package, or that its data for this kind of package is incomplete
- **THEN** the assessment SHALL stay active and be marked as unconfirmed

#### Scenario: Reactivation preserves logical history

- **GIVEN** a resolved package/CVE assessment
- **WHEN** the service reports the finding again
- **THEN** the same logical assessment SHALL reactivate without duplicating an active finding
- **AND** first-seen history SHALL be retained

### Requirement: Installed Packages Are Checked By A Vulnerability Service

Core SHALL ask the configured vulnerability service about every distinct
combination of package set and platform of the current scans, and SHALL store the
answer. It SHALL ask again when the service reports a newer data version. It SHALL
NOT ask about the same combination twice for the same data version. Requests SHALL
have deadlines and a bounded number of retries, and a failed check SHALL be
repeated without operator action and SHALL NOT hold up other checks.

#### Scenario: Hosts with the same packages

- **GIVEN** two hosts have the same packages and platform
- **WHEN** the checks run
- **THEN** the service SHALL be asked once
- **AND** both hosts SHALL get the assessments of the answer

#### Scenario: New data

- **GIVEN** a package set was checked
- **WHEN** the service reports another data version
- **THEN** the package set SHALL be checked again
- **AND** assessments that the service no longer reports SHALL resolve

#### Scenario: One question fails

- **GIVEN** the service refuses the question about one package set
- **WHEN** the checks run
- **THEN** the other package sets SHALL be checked
- **AND** the refused question SHALL be repeated later

### Requirement: Vulnerability Checks Send No Identifying Data

A request to the vulnerability service SHALL contain only the platform and the
kind, name, version, architecture, source package and package URL of packages. It
SHALL NOT contain host names, addresses, device or agent ids, users or file paths.

#### Scenario: Package URL with a local qualifier

- **GIVEN** a package URL has a qualifier that names a local path or download address
- **WHEN** the request is built
- **THEN** the request SHALL NOT contain that qualifier

### Requirement: The Vulnerability Service Key Is A Stored Credential

The address of the vulnerability service SHALL be built into core and SHALL NOT be changeable by settings, environment or deployment values. The settings SHALL hold a switch that turns downloading on or off, off by default, and SHALL refer to a credential in `platform.network_credential_secrets` chosen from the stored credentials of the vulnerability service; the settings page SHALL NOT accept a key. Core SHALL make no request to the service while downloading is off or no key is chosen, for a scheduled sync and a sync started on demand; importing a bundle SHALL work either way. The settings page SHALL link to the sign-up page of the service in a new tab. The credential SHALL list the settings as its user and SHALL NOT be deletable while they refer to it. Reading the settings SHALL require `settings.integrations.manage`. Switching downloading on or off or changing the key SHALL require `settings.credentials.manage` in addition, because both decide whether a stored key is sent.

#### Scenario: Downloading switched on without a key

- **GIVEN** downloading is switched on and no key is chosen
- **WHEN** a sync runs or an operator starts one
- **THEN** no request SHALL be made
- **AND** the settings page SHALL ask for a key to be chosen

#### Scenario: Downloading switched off

- **GIVEN** downloading is switched off and a key is chosen
- **WHEN** a sync runs or an operator starts one
- **THEN** no request SHALL be made and the key SHALL NOT be read

#### Scenario: Change without the permission to manage credentials

- **GIVEN** a user has `settings.integrations.manage` and not `settings.credentials.manage`
- **WHEN** the user tries to switch downloading on or off or change the key
- **THEN** the change SHALL be refused and the settings SHALL stay as they are
- **AND** the settings page SHALL show whether downloading is on, whether a key is set and the state of the service, without a form

#### Scenario: Delete the key in use

- **GIVEN** the settings refer to a credential
- **WHEN** an operator deletes that credential
- **THEN** the deletion SHALL be refused
- **AND** the usage of the credential SHALL name the vulnerability service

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

The matcher SHALL decide a CVE once per distinct package version and SHALL store
the outcome and its evidence as a package verdict. It SHALL NOT repeat the
decision for each host.

Rules that depend on the host SHALL be applied only by core. Core SHALL store with
the current scan which packages do not count, which verdicts are only possible and
which conditional verdicts hold on the host. Readers SHALL use that result and
SHALL NOT apply the rules themselves.

A verdict that is only possible on a host SHALL give a candidate with the reason,
also when its outcome is fixed or not affected.

When the set or the facts of a host change, the same evaluation SHALL update the
assessments of the added and removed packages, of other versions of them, and of
every package or conditional verdict whose place in the stored result changed.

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

#### Scenario: Conditional verdict changes

- **GIVEN** a host that was evaluated before a conditional verdict of one of its packages changed
- **WHEN** the matcher processes the change
- **THEN** it SHALL evaluate the host again and SHALL store the new result

#### Scenario: Kernel that does not decide

- **GIVEN** a host with an installed kernel that is not the deciding one
- **WHEN** a verdict exists for that kernel
- **THEN** it SHALL neither be confirmed on the host nor be shown as a possible match

#### Scenario: Kernel no longer decides

- **GIVEN** a host with a confirmed assessment for its deciding kernel
- **WHEN** another kernel package becomes the deciding one and the old kernel stays installed
- **THEN** the evaluation of that change SHALL resolve the assessment of the old kernel
- **AND** it SHALL NOT wait for the daily run

#### Scenario: Contradicting operating system evidence

- **GIVEN** a package of another distribution than the one its host reports
- **WHEN** an affected verdict is applied to that host
- **THEN** the result SHALL be a candidate and SHALL NOT be confirmed

#### Scenario: Fixed verdict with contradicting operating system evidence

- **GIVEN** a package of another distribution than the one its host reports
- **AND** a generic CPE match that the data of the package's distribution overrides as fixed or not affected
- **WHEN** the verdict is applied to that host
- **THEN** the result SHALL be a candidate with the contradicting evidence as its reason
- **AND** on a host without such a contradiction the match SHALL stay overridden

#### Scenario: Failed advisory run

- **WHEN** an advisory feed run fails or is incomplete
- **THEN** no verdict SHALL change and no assessment SHALL resolve because of it

### Requirement: Inventory Storage Is Bounded By Distinct Content

Core SHALL remove package sets, library paths and verdicts that no retained scan
refers to. It SHALL keep every set and package that an unconfirmed outbox or queue
row refers to, and every package that an assessment refers to. Storage SHALL NOT
grow with repeated scans of unchanged hosts, and resolved matching evidence SHALL
NOT be kept without limit. Every table of this capability SHALL have a retention
rule that a scheduled job applies in bounded batches.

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
- **AND** no assessment and no unconfirmed outbox or queue row refers to the old packages
- **WHEN** the retention time of its old scans and of the unused packages has passed
- **THEN** the old set, its verdicts and the unused packages SHALL be removed

#### Scenario: Outbox row is older than the scan retention

- **GIVEN** an unconfirmed outbox row that names a replaced scan's set
- **WHEN** the retention job runs after the scan retention of that scan has passed
- **THEN** that set and its packages SHALL be kept until the row is confirmed

#### Scenario: Package that nobody has any more

- **GIVEN** a current package count or CPE count of zero
- **WHEN** it has been zero for longer than the scan retention
- **THEN** the retention job SHALL remove the count if the zero was recorded in the history
- **AND** it SHALL keep the count otherwise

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

### Requirement: Inventory History Has One Writer And One Store

The ingest transaction SHALL write no history, only an outbox row. A job SHALL
derive the scan record and the package changes from the previous and the new set
and SHALL publish them on JetStream.

Fleet host counts SHALL be recorded once per hour and not per scan. An hourly job
SHALL publish the current count of each package and CPE whose count changed since it
was last recorded. The run for an hour SHALL publish only counts whose last recorded
hour is earlier than that hour or unset. A record SHALL be identified by its hour and its package or CPE
and SHALL replace an earlier one with the same identity. A count SHALL be marked as
recorded only after JetStream has stored its record.

EventWriter SHALL be the only writer of the history. It SHALL store it in
StarRocks when StarRocks is enabled and in the CNPG hypertables otherwise, never in
both. Every reader of the history SHALL read the store that is written.

#### Scenario: StarRocks is enabled

- **GIVEN** StarRocks is enabled
- **WHEN** a host reports a changed package list
- **THEN** EventWriter SHALL store the scan record and the package changes in StarRocks
- **AND** it SHALL store the changed host counts there after the next hourly run
- **AND** no history row SHALL be written to CNPG

#### Scenario: StarRocks is not enabled

- **GIVEN** StarRocks is not enabled
- **WHEN** a host reports a changed package list
- **THEN** EventWriter SHALL store the same records in the CNPG hypertables

#### Scenario: History record is delivered twice

- **WHEN** JetStream delivers a history record that is already stored
- **THEN** the history SHALL still contain it once

#### Scenario: Hourly count run is repeated

- **GIVEN** a count run stopped after it published some records
- **WHEN** the run is repeated for the same hour
- **THEN** there SHALL be one record for that hour and each changed package or CPE

#### Scenario: Count changes again before a run is repeated

- **GIVEN** the run for 10:00 recorded a change from 5 to 8 hosts and stopped at a later count
- **AND** the count then rose to 9
- **WHEN** the run for 10:00 is repeated
- **THEN** the record for 10:00 SHALL stay at 8 hosts with a net change of 3
- **AND** the next hourly run SHALL record 9 hosts with a net change of 1

#### Scenario: Hourly count run is late

- **GIVEN** a count changed and the run of that hour did not take place
- **WHEN** the next run takes place
- **THEN** it SHALL record the count of its own time
- **AND** no changed count SHALL be left out

### Requirement: Application Library Readers Need A Passed Load Test

The readers for application libraries SHALL be on by default only after a load
test with 10,000 hosts, 2,000 packages each and 200,000 distinct packages has
shown that ingest and matching keep up with the default scan cadence.

#### Scenario: Load test has not passed

- **WHEN** the load test has not passed
- **THEN** application library readers SHALL run only where an operator turned them on

## MODIFIED Requirements

### Requirement: Vulnerability Applicability Uses Deterministic Authority Precedence

The endpoint vulnerability matcher SHALL adjudicate all evidence for a
device/package/CVE using deterministic scope and authority precedence. Trusted
exact VEX evidence SHALL outrank exact distro package evidence, which SHALL
outrank applicable NVD configuration/CPE evidence, which SHALL outrank generic
CPE, vendor/product, or name evidence. Ubuntu candidate retrieval SHALL use the
versioned exact product lookup key and indexed global product-set membership, then
exact-check version, release/channel, architecture, source/binary scope, and
parent correlation. Neither the lookup key nor advisory raw JSON SHALL establish
applicability.

The result SHALL be stored once per package version and CVE as a package verdict.
A verdict with outcome fixed or not affected SHALL be stored when it overrides a
match of another source, with its authority, comparison evidence, justification
and product scope. Where no other source matched, fixed and not affected outcomes
SHALL NOT be stored.

#### Scenario: Fresh Ubuntu affected assertion confirms candidate

- **GIVEN** a distro-managed package has a generic NVD candidate
- **AND** a fresh trusted Ubuntu assertion matches its CVE, provider, release, source/binary package, and affected version
- **WHEN** matching runs
- **THEN** the endpoint assessment SHALL be confirmed with disposition `affected`
- **AND** the Ubuntu assertion SHALL be recorded as the winning authority while NVD severity and reference evidence remains available

#### Scenario: Exact Ubuntu assertion discovers an affected package

- **GIVEN** a current distro-managed package has no generic coordinate match or existing vulnerability assessment
- **AND** a fresh trusted Ubuntu assertion references an exact product-set member matching its CVE, release, source/binary package, version, architecture, and parent context
- **WHEN** matching runs
- **THEN** the indexed product and product-set lookup SHALL seed a package/CVE assessment
- **AND** the assessment SHALL be confirmed with disposition `affected` using the Ubuntu assertion as its authority
- **AND** the absence of generic coordinate evidence SHALL NOT prevent the assessment from being created

#### Scenario: Fixed assertion overrides generic CPE

- **GIVEN** a distro-managed package has a generic NVD candidate
- **AND** fresh trusted Ubuntu evidence proves its full dpkg version is at or above the applicable fixed version
- **WHEN** matching runs
- **THEN** the generic candidate SHALL NOT remain a confirmed active vulnerability
- **AND** the package verdict SHALL retain the fixed disposition, fixed version, authority, and comparison evidence

#### Scenario: Not-affected assertion overrides generic CPE

- **GIVEN** a distro-managed package has a generic NVD candidate
- **AND** a fresh trusted exact in-scope VEX statement says `not_affected`
- **WHEN** matching runs
- **THEN** the generic candidate SHALL NOT remain a confirmed active vulnerability
- **AND** the VEX justification and product scope SHALL be retained with the package verdict

#### Scenario: Fixed assertion without another match

- **GIVEN** a distro-managed package that no other source matches for a CVE
- **AND** fresh trusted evidence says that its version is fixed or not affected
- **WHEN** matching runs
- **THEN** no verdict SHALL be stored for that package and CVE

#### Scenario: Product-set prefilter cannot manufacture an exact match

- **GIVEN** an endpoint package lookup key finds a product set but the normalized product has another release, architecture, source/binary scope, version, or parent context
- **WHEN** matching adjudicates that VEX statement
- **THEN** the prefilter hit SHALL NOT be treated as an exact in-scope assertion
- **AND** missing scope required for a negative decision SHALL remain candidate or unknown rather than suppressing the package

#### Scenario: Generic evidence without distro assertion remains candidate

- **GIVEN** a distro-managed package matches generic CPE or vendor/product evidence
- **AND** no fresh trusted exact distro assertion applies
- **WHEN** matching runs
- **THEN** the package/CVE SHALL remain an unverified candidate
- **AND** it SHALL NOT be presented as vendor-confirmed affected

#### Scenario: Equal-authority assertions conflict

- **GIVEN** two fresh equally specific trusted assertions produce contradictory dispositions for the same package/CVE scope
- **WHEN** matching runs
- **THEN** the assessment SHALL remain candidate with a conflict reason
- **AND** the matcher SHALL NOT choose a winner by load order or provider name

#### Scenario: KEV enriches but does not establish applicability

- **GIVEN** a CVE is in KEV or has EPSS, exploit, CVSS, or priority metadata
- **WHEN** its package applicability is candidate, fixed, not affected, or unknown
- **THEN** that metadata SHALL NOT promote the assessment to confirmed affected
- **AND** KEV priority SHALL apply only after independent applicability confirmation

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

A device SHALL have one assessment per application library and CVE, also when
several versions are installed. It SHALL be affected while any installed version is
affected, and SHALL name every vulnerable version with its fixed version and paths.
Its installed version SHALL be the lowest vulnerable one.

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

- **GIVEN** a stored assessment exists for a device, logical package, and CVE
- **WHEN** a complete inventory observes another installed version of that same logical package
- **THEN** matching SHALL update the existing assessment and its current endpoint-package reference
- **AND** the assessment UUID and first-seen history SHALL remain unchanged

#### Scenario: Several vulnerable versions of one library

- **GIVEN** a device with two vulnerable versions and one fixed version of the same library
- **WHEN** matching completes
- **THEN** there SHALL be one confirmed affected assessment for the library and the CVE
- **AND** it SHALL name both vulnerable versions with their fixed versions and paths, and not the fixed copy
- **AND** its installed version SHALL be the lower of the two

#### Scenario: One of two vulnerable versions is removed

- **GIVEN** an assessment that names two vulnerable versions of a library
- **WHEN** a complete inventory no longer contains one of them
- **THEN** the same assessment SHALL stay confirmed affected and SHALL name only the other version

#### Scenario: Distinct package scopes do not collide

- **GIVEN** two packages differ by provider release, ecosystem, binary/source identity, architecture, or source scope
- **WHEN** their logical package keys are derived
- **THEN** their package identity keys SHALL be distinct
- **AND** nil and blank tuple components SHALL not collapse to the same encoding

### Requirement: Completed Reconciliation Drives Match Lifecycle

The matcher SHALL reconcile assessment transitions only after a complete match
run against complete current feed generations. The id and first-seen time of a
stored assessment SHALL survive candidate, confirmed, resolved, and reactivated
transitions.

First seen of a stored assessment SHALL be the time it was first confirmed on the
device. A candidate that is not stored SHALL show the time its package verdict was
created.

#### Scenario: Candidate becomes confirmed

- **GIVEN** an active candidate exists for a current package/CVE
- **AND** a fresh exact affected assertion becomes current
- **WHEN** matching completes
- **THEN** the assessment SHALL transition to active confirmed affected
- **AND** it SHALL record the transition authority and generation
- **AND** an assessment that was already stored SHALL retain its id and first-seen time
- **AND** an assessment that was not stored SHALL be stored with the time of this confirmation as first seen

#### Scenario: Package removal or fixed upgrade resolves

- **GIVEN** an active assessment exists
- **WHEN** a complete newer inventory removes the package or changes it outside the affected native-version scope
- **THEN** the assessment SHALL resolve
- **AND** findings and risk SHALL converge without an agent-side vulnerability scan

#### Scenario: Environmental mismatch resolves generic match

- **GIVEN** an existing active generic match relied on an NVD configuration whose required environment is now known to be false
- **WHEN** a complete matcher run evaluates that evidence
- **THEN** the match SHALL cease to be active confirmed affected
- **AND** the environmental mismatch SHALL be recorded as the transition reason of a stored assessment

#### Scenario: Failed feed run cannot resolve by omission

- **GIVEN** active assessments exist and a feed run fails or loads only a partial generation
- **WHEN** the matcher or feed finalizer handles the failure
- **THEN** no assessment SHALL resolve solely because evidence was absent from that run
- **AND** the last complete generation SHALL remain available with its freshness state

#### Scenario: Reactivation preserves logical history

- **GIVEN** a resolved package/CVE assessment that is still stored becomes applicable again after package downgrade, reinstall, or new authoritative evidence
- **WHEN** matching completes
- **THEN** the same logical assessment SHALL reactivate without duplicating an active finding
- **AND** first-seen history and the new transition evidence SHALL be retained

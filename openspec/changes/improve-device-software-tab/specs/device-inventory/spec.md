## ADDED Requirements

### Requirement: Software Tab Starts With The State Of The Host

The device Software tab SHALL start with one plain sentence that says whether
packages need an update, whether known vulnerabilities have no fix yet, whether
no known vulnerabilities were found, or why there is no answer. It SHALL present
the host as free of known vulnerabilities without reservation only when every
package of a recent complete scan was checked against complete data.

#### Scenario: Packages need an update

- **GIVEN** three installed packages have a known vulnerability with a fixed version
- **WHEN** an operator opens the Software tab
- **THEN** the first sentence SHALL say that 3 packages need an update

#### Scenario: Nothing was checked

- **GIVEN** no vulnerability service is configured and there are no earlier results
- **WHEN** an operator opens the Software tab
- **THEN** the first sentence SHALL say that the host is not checked and why
- **AND** the package list SHALL have no column and no filter for vulnerabilities

#### Scenario: One package was not checked

- **GIVEN** the vulnerability service judged all packages of a host except one
- **WHEN** an operator opens the Software tab
- **THEN** the package list SHALL mark that package as not checked

#### Scenario: Complete data with a remark

- **GIVEN** the service names complete data and a reason why it says less than it seems
- **WHEN** an operator opens the Software tab
- **THEN** a note below the first sentence SHALL show that reason
- **AND** the host SHALL still be presented as free of known vulnerabilities when nothing else limits the check

### Requirement: Software Tab Lists Are Paged

Every list of the device Software tab SHALL render at most 20 rows. The lists of
packages and vulnerabilities SHALL be read from the database one page at a time.
The installed packages SHALL be searchable by name and filterable by source and
by known vulnerabilities.

#### Scenario: Host with many packages

- **GIVEN** a host with 1,500 installed packages
- **WHEN** an operator opens the Software tab
- **THEN** the package list SHALL show 20 packages and the total number

#### Scenario: Refresh keeps the place

- **GIVEN** an operator is on the third page of the package list
- **WHEN** the software of the host is read again
- **THEN** the tab SHALL stay on that page

## MODIFIED Requirements

### Requirement: Software Vulnerability UI Distinguishes Confirmed Candidate Resolved And Stale Evidence

The device Software UI SHALL list each vulnerable package once: as a package to
update when a fixed version exists for a confirmed affected vulnerability, as a
package without a fix when it only has confirmed affected vulnerabilities without
a fixed version, and as possibly vulnerable when it only has candidates. Confirmed
totals SHALL exclude candidates, fixed, not-affected, unknown, and resolved
evidence.

#### Scenario: Package to update

- **GIVEN** a package has active confirmed affected assessments with a fixed version
- **WHEN** an operator opens the Software tab
- **THEN** its row SHALL show the installed version, the version to update to, and the number and worst severity of the vulnerabilities the update fixes
- **AND** packages with actively exploited vulnerabilities SHALL come first
- **AND** opening the row SHALL show its vulnerabilities, with those that have no fix yet

#### Scenario: Candidate is visibly uncertain

- **GIVEN** a package only has active candidate assessments
- **WHEN** an operator views the Software tab or package details
- **THEN** the UI SHALL say that the package is possibly vulnerable
- **AND** it SHALL NOT count the package as one with known vulnerabilities

#### Scenario: Stale evidence never claims patched state

- **GIVEN** the latest check could not confirm an earlier vulnerability
- **WHEN** the operator opens the package
- **THEN** the UI SHALL still show the vulnerability and say that the latest check could not confirm it
- **AND** it SHALL NOT state that the package is patched or not affected

## ADDED Requirements

### Requirement: Debian Packages Are Decided By Debian Security Data

The endpoint vulnerability matcher SHALL decide Debian packages with fresh
Debian Security Tracker assertions for the same release and source package. It
SHALL compare source versions with the dpkg algorithm. Each distribution's
assertions SHALL apply only to packages of that distribution and release. A CVE
that Debian does not list for the package SHALL remain unknown.

#### Scenario: Installed version is below the fix

- **GIVEN** a `bookworm` package built from source `example` at version `2.1-1`
- **AND** a fresh Debian assertion with fixed version `2.1-1+deb12u1`
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and that fixed version
- **AND** the result SHALL NOT depend on an NVD match existing

#### Scenario: Installed version has the fix

- **GIVEN** a `bookworm` package with a generic NVD candidate, at or above Debian's fixed version
- **WHEN** matching runs
- **THEN** the candidate SHALL be resolved with disposition `fixed`

#### Scenario: Binary package differs from its source package

- **GIVEN** binary package `libexample1` built from source `example`
- **WHEN** matching runs
- **THEN** the assertion for source `example` SHALL apply to `libexample1`

#### Scenario: Assertions do not cross distributions

- **GIVEN** an Ubuntu package and a Debian assertion for the same source package and CVE
- **WHEN** matching runs
- **THEN** the Debian assertion SHALL neither confirm nor rule out the Ubuntu package

#### Scenario: Kernel headers are not a kernel

- **GIVEN** a host with `linux-libc-dev` and a `linux-image` package installed
- **AND** a Debian assertion for source `linux`
- **WHEN** matching runs
- **THEN** the assertion SHALL apply to the `linux-image` package
- **AND** it SHALL NOT apply to `linux-libc-dev`

### Requirement: Findings The Vendor Rates Unimportant Are Kept Apart

The system SHALL keep the distribution's own rating with each confirmed
finding. A finding that the distribution rates unimportant SHALL be shown in
its own section and SHALL NOT count toward the confirmed total, the risk score
or alerts.

#### Scenario: Debian rates an issue unimportant

- **GIVEN** a confirmed affected package whose Debian urgency is `unimportant`
- **WHEN** the Software tab and the risk score are produced
- **THEN** the finding SHALL appear in the section for unimportant findings
- **AND** the confirmed total and the risk score SHALL be unchanged by it

### Requirement: Vulnerability Coverage Is Stated Per Host

The Software tab SHALL state, for each distribution and release found on a
host, whether its packages were checked against that distribution's security
data and when that data was last complete. The states SHALL be checked, out of
date, not loaded yet, turned off, and no source. The page SHALL NOT say that no
vulnerabilities were found, or show a risk level, for a host with a
distribution that was not checked.

#### Scenario: Host is checked and clean

- **GIVEN** every distribution on a host is checked and no finding is confirmed
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL say that no confirmed vulnerabilities were found
- **AND** it SHALL name the security data used and its age

#### Scenario: No security data for the distribution

- **GIVEN** a host whose packages belong to a distribution without a feed
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL say that the packages were not checked because no security data exists for that distribution
- **AND** the risk level SHALL read as not assessed

#### Scenario: Feed has never completed

- **GIVEN** a host whose distribution has an enabled feed that has never completed
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL say that the security data has not loaded yet
- **AND** it SHALL link to the feeds page for a user allowed to open it

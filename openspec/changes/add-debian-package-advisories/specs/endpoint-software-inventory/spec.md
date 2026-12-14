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

### Requirement: Vulnerable Packages Are Confirmed Whatever Their Rating

The system SHALL list every installed package that the distribution's fresh
security data says is vulnerable as a confirmed vulnerability. A distribution's
rating SHALL change only the severity.

#### Scenario: Debian rates an issue unimportant

- **GIVEN** an installed package that is affected according to Debian, with urgency `unimportant`
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected`
- **AND** its severity SHALL be low

### Requirement: Missing Security Data Is Not Reported As A Clean Host

The Software tab SHALL NOT say that a host has no confirmed vulnerabilities
when a distribution found on the host has no complete and fresh security data.
It SHALL state the reason instead.

#### Scenario: No security data for the distribution

- **GIVEN** a host without confirmed findings whose packages belong to a distribution without a feed
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that ServiceRadar has no security data for that distribution

#### Scenario: Feed has never completed

- **GIVEN** a host without confirmed findings whose distribution has an enabled feed that has never completed
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that the security data has not finished loading

#### Scenario: Host is clean

- **GIVEN** a host without confirmed findings and fresh security data for every distribution on it
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that there are no confirmed vulnerabilities

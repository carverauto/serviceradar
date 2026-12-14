## ADDED Requirements

### Requirement: Packages Are Decided By Their Distribution's Security Data

The endpoint vulnerability matcher SHALL decide a distribution package with
fresh security data of the same distribution and release, and SHALL compare
versions with that distribution's ordering. One distribution's data SHALL NOT
decide for another distribution's packages. A CVE that the source does not list
for the package SHALL remain unknown.

#### Scenario: Installed version is below the fix

- **GIVEN** a `bookworm` package built from source `example` at version `2.1-1`
- **AND** fresh Debian data with fixed version `2.1-1+deb12u1`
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
- **THEN** the data for source `example` SHALL apply to `libexample1`

#### Scenario: Data does not cross distributions

- **GIVEN** an Ubuntu package and Debian data for the same source package and CVE
- **WHEN** matching runs
- **THEN** the Debian data SHALL neither confirm nor rule out the Ubuntu package

#### Scenario: Kernel headers are not a kernel

- **GIVEN** a host with `linux-libc-dev` and a `linux-image` package installed
- **AND** Debian data for source `linux`
- **WHEN** matching runs
- **THEN** the data SHALL apply to the `linux-image` package
- **AND** it SHALL NOT apply to `linux-libc-dev`

#### Scenario: RPM without an epoch

- **GIVEN** an installed rpm without an epoch and a fixed version written with epoch 0
- **WHEN** matching runs
- **THEN** the two versions SHALL be compared as having the same epoch

#### Scenario: Extended support release has its own fix

- **GIVEN** an installed rpm at `2.0-5.el9_4.3`
- **AND** fixes at `2.0-5.el9_4.2` for extended support and `2.0-9.el9_6` for the general release
- **WHEN** matching runs
- **THEN** the assessment SHALL have disposition `fixed`

#### Scenario: Fix belongs to another module stream

- **GIVEN** an installed module package of stream 15
- **AND** a fix that exists only for stream 16
- **WHEN** matching runs
- **THEN** that fix SHALL neither confirm nor rule out the installed package

#### Scenario: Windows build is below the fixed build

- **GIVEN** a Windows host that reports a build below the fixed build Microsoft lists for its product
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and that fixed build

### Requirement: The Running Linux Kernel Is Checked

The Linux agent SHALL report the running kernel release. The matcher SHALL
attach kernel vulnerabilities to the kernel image that is running, and SHALL
decide a distribution kernel with the distribution's data and not with
kernel.org version ranges.

#### Scenario: Running kernel is vulnerable

- **GIVEN** a host that runs a kernel image below the distribution's fixed version
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` on that image package

#### Scenario: Fixed kernel is installed but not running

- **GIVEN** a host that runs a vulnerable kernel and has the fixed kernel image installed
- **WHEN** an operator opens the finding
- **THEN** it SHALL be confirmed
- **AND** it SHALL say that a restart is needed

#### Scenario: Old kernel is installed but not running

- **GIVEN** a host that runs a fixed kernel and still has a vulnerable kernel image installed
- **WHEN** matching runs
- **THEN** the old image SHALL be reported as installed but not running
- **AND** it SHALL NOT raise the host's risk

#### Scenario: Upstream range covers a distribution kernel

- **GIVEN** a distribution kernel whose upstream version is inside a kernel.org range
- **AND** distribution data that says the installed version is fixed
- **WHEN** matching runs
- **THEN** the assessment SHALL have disposition `fixed`

### Requirement: macOS Hosts Are Checked

The macOS agent SHALL report the macOS version, Homebrew packages and installed
applications. The matcher SHALL decide the macOS version with the NVD version
range for the installed major version.

#### Scenario: macOS is behind on updates

- **GIVEN** a host on macOS 26.4
- **AND** a CVE whose NVD range for macOS is from 26.0 up to but excluding 26.5
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and fixed version 26.5

#### Scenario: Range belongs to another major version

- **GIVEN** a host on macOS 26.5
- **AND** a CVE with the ranges 15.0 to 15.8, 26.0 to 26.5 and 27.0 to 27.1, each excluding its upper bound
- **WHEN** matching runs
- **THEN** the host SHALL NOT be reported as affected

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

## ADDED Requirements

### Requirement: Packages Are Decided By Their Distribution's Security Data

The endpoint vulnerability matcher SHALL decide a distribution package with
fresh security data of the same distribution and release, and SHALL compare
versions with that distribution's ordering. One distribution's data SHALL NOT
decide for another distribution's packages, with two exceptions: Red Hat's data
SHALL decide for CentOS Linux 6 to 8, and Ubuntu's data SHALL decide for a
Proxmox VE kernel whose package changelog names the Ubuntu kernel version it is
built from. A CVE that the source does not list for the package SHALL remain
unknown.

NVD SHALL NOT confirm a vulnerability for a package, library, kernel or operating
system that has its own source, whatever the state of that source's feed. An NVD
product guessed from a package name alone SHALL NOT confirm anything.

The Windows and macOS agents SHALL report the operating system as one package in
the package list, with the product as name and the full build or macOS version as
version. It SHALL be matched like any other package. These agents SHALL scan on
their own, without an add-on or a profile, when the inventory is enabled.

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

- **GIVEN** a host with `linux-libc-dev` installed that runs the kernel of an installed `linux-image` package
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

#### Scenario: Minor update inside a module stream

- **GIVEN** an installed module package at `15.4`
- **AND** module fixes for one CVE at `13.9` with range start `13.0` and at `15.6` with range start `0`
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and fixed version `15.6`

#### Scenario: Range has no fix

- **GIVEN** an installed rpm that is covered by a range with a last affected version, or by a range with only a start
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and no fixed version

#### Scenario: Own source is out of date

- **GIVEN** an installed npm library with an applicable NVD match
- **AND** npm data that is out of date, turned off, or does not list the CVE
- **WHEN** matching runs
- **THEN** the assessment SHALL remain a candidate

#### Scenario: CentOS Stream has no data

- **GIVEN** a CentOS Stream 9 package and Red Hat data for the same package name
- **WHEN** matching runs
- **THEN** the Red Hat data SHALL neither confirm nor rule out the package

#### Scenario: Azure Linux fix has no distribution tag

- **GIVEN** an installed Azure Linux 3 package at `1.2-3.azl3` and a fixed version `1.2-3`
- **WHEN** matching runs
- **THEN** the assessment SHALL have disposition `fixed`

#### Scenario: Alpine package is decided by its origin

- **GIVEN** Alpine package `libexample` built from origin `example` at `3.1.4_p2-r0` on release 3.20
- **AND** Alpine `v3.20` data for `example` with fixed version `3.1.4_p2-r1`
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and that fixed version

#### Scenario: Alpine names two fixes

- **GIVEN** an Alpine entry with fixed versions `1.2.4-r0` and `1.2.7-r1`
- **AND** an installed package at `1.2.4-r0`
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and fixed version `1.2.7-r1`

#### Scenario: Agent does not report the origin

- **GIVEN** an Alpine package without an origin in the scan
- **WHEN** matching runs
- **THEN** Alpine's data SHALL neither confirm nor rule out the package

#### Scenario: Host has no other package

- **GIVEN** a Windows or macOS host on which no other software is found
- **WHEN** the host is scanned and matching runs
- **THEN** its inventory SHALL contain the operating system package
- **AND** that package SHALL be matched

#### Scenario: Operating system is updated

- **GIVEN** a Windows or macOS host with a confirmed finding for the operating system
- **WHEN** the next full scan reports the fixed build or version
- **THEN** the package list SHALL count as changed
- **AND** the finding SHALL be resolved

#### Scenario: Windows build is below the fixed build

- **GIVEN** a Windows host that reports a build below the fixed build Microsoft lists for its product
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and that fixed build

#### Scenario: Windows host receives hotpatches

- **GIVEN** a CVE for which Microsoft lists a monthly update and a hotpatch with a lower build
- **AND** a host whose build is the one of the hotpatch
- **WHEN** matching runs
- **THEN** the host SHALL NOT be reported as affected

### Requirement: The Running Linux Kernel Is Checked

The Linux agent SHALL report the running kernel release with every scan report,
also one without package changes. The system SHALL keep it on the current scan
and SHALL match the host again when it changes. The matcher SHALL report kernel
vulnerabilities for the running kernel only, or for the newest installed one when
the running kernel is not known. It SHALL decide a distribution kernel with the
distribution's data. It SHALL use the OSV `Linux` version ranges only for a kernel
release that no installed package provides. An agent in a container SHALL report
that it has no kernel of its own, and no kernel SHALL then be matched.

#### Scenario: Running kernel is vulnerable

- **GIVEN** a host that runs a kernel image below the distribution's fixed version
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` on that image package

#### Scenario: Fixed kernel is installed but not running

- **GIVEN** a host that runs a vulnerable kernel and has the fixed kernel image installed
- **WHEN** an operator opens the finding
- **THEN** it SHALL be confirmed
- **AND** it SHALL say that a restart is needed

#### Scenario: Unchanged scan before the restart

- **GIVEN** a host that runs a vulnerable kernel, has the fixed kernel installed, and has a confirmed finding
- **WHEN** it sends a scan report without package changes
- **THEN** the finding SHALL stay confirmed for the running kernel

#### Scenario: Host restarts into the fixed kernel

- **GIVEN** the same host after a restart into the fixed kernel
- **WHEN** it sends a scan report without package changes
- **THEN** the host SHALL be matched again
- **AND** the finding SHALL be resolved

#### Scenario: Old kernel is installed but not running

- **GIVEN** a host that runs a fixed kernel and still has a vulnerable kernel image installed
- **WHEN** matching runs
- **THEN** the old image SHALL NOT be reported

#### Scenario: Running kernel is not known

- **GIVEN** a host with two installed kernel images that does not report its running kernel
- **WHEN** matching runs
- **THEN** only the newest installed image SHALL be checked

#### Scenario: Agent in a container

- **GIVEN** an agent in a container whose image contains a vulnerable kernel package
- **WHEN** matching runs
- **THEN** no kernel vulnerability SHALL be reported for the container

#### Scenario: Two versions of one kernel package

- **GIVEN** a host with two installed versions of the rpm `kernel-core` that runs the older, vulnerable one
- **WHEN** inventory is updated and matching runs
- **THEN** both versions SHALL be in the inventory
- **AND** the assessment SHALL be confirmed for the running version

#### Scenario: Kernel file belongs to a package

- **GIVEN** a kernel file in `/boot` whose release an installed package provides
- **WHEN** matching runs
- **THEN** the file SHALL NOT be matched with the OSV `Linux` ranges

#### Scenario: Kernel without a package

- **GIVEN** a host that runs a kernel release that no installed package provides
- **AND** an OSV `Linux` range that contains its version
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected`

#### Scenario: Proxmox VE kernel

- **GIVEN** a Proxmox VE host that runs a kernel whose package changelog names its Ubuntu base version
- **AND** fresh Ubuntu data for source `linux`, in the Ubuntu release that first shipped that kernel series, with a fixed version above that base version
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected`

#### Scenario: Proxmox VE kernel cannot be mapped

- **GIVEN** a Proxmox VE kernel whose Ubuntu base version or Ubuntu release is not known
- **WHEN** matching runs
- **THEN** Ubuntu data SHALL neither confirm nor rule out the kernel

#### Scenario: Upstream range covers a distribution kernel

- **GIVEN** a distribution kernel whose upstream version is inside a kernel.org range
- **AND** distribution data that says the installed version is fixed
- **WHEN** matching runs
- **THEN** the assessment SHALL have disposition `fixed`

### Requirement: macOS Hosts Are Checked

The macOS agent SHALL report the macOS version, Homebrew packages and installed
applications. The matcher SHALL decide the macOS version with the SOFA feed, by
comparing it with the versions that fixed a CVE in the installed major version.
Homebrew packages and applications SHALL be decided with NVD, and only when the
scanner's product mapping names their NVD product.

The agent SHALL report the folder of an application only when `collect_paths` is
on, because it can contain a user's name.

#### Scenario: NVD product is guessed from the name

- **GIVEN** a Homebrew package whose NVD product is known only from its name
- **WHEN** matching runs
- **THEN** the assessment SHALL be a candidate at most

#### Scenario: macOS is behind on updates

- **GIVEN** a host on macOS 26.4
- **AND** a CVE that the SOFA feed lists as fixed in macOS 26.5
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed with disposition `affected` and fixed version 26.5

#### Scenario: Fix belongs to another major version

- **GIVEN** a host on macOS 26.5
- **AND** a CVE that was fixed in macOS 15.8, 26.5 and 27.1
- **WHEN** matching runs
- **THEN** the host SHALL NOT be reported as affected

### Requirement: Application Libraries Are Reported And Checked

The agent SHALL report the application libraries that are installed or deployed
on a host, with the paths where they were found. Readers for lock files and
manifests of source checkouts SHALL be off by default, except for ecosystems
where a deployment has no other record. An operator SHALL be able to add any
scanner reader by name. The matcher SHALL decide a library with the data of its
ecosystem and that ecosystem's version ordering.

Every installed version of a library SHALL be kept, with its own paths, in full
and in delta updates. The agent SHALL replace the user's folder name in a path by
`*` unless `collect_paths` is on, and the scan SHALL state which was done.

#### Scenario: Vulnerable library in a nested archive

- **GIVEN** a Java application archive that contains a library archive with a vulnerable version
- **WHEN** the host is scanned and matching runs
- **THEN** the library SHALL be listed with its path
- **AND** the assessment SHALL be confirmed with disposition `affected`

#### Scenario: Source checkout

- **GIVEN** a directory with a `package-lock.json` and no installed modules
- **WHEN** the host is scanned with the default readers
- **THEN** the packages named in the lock file SHALL NOT be reported

#### Scenario: Several copies of one library

- **GIVEN** a host with a vulnerable and a fixed version of the same library
- **WHEN** matching runs
- **THEN** there SHALL be one confirmed finding for the library and the advisory
- **AND** it SHALL name the vulnerable version and its paths, and not the fixed copy

#### Scenario: Library in a user's folder

- **GIVEN** a library below `/home/user01/app` and `collect_paths` turned off
- **WHEN** the host is scanned
- **THEN** its path SHALL be reported below `/home/*/app`
- **AND** the scan SHALL state that user names were replaced

#### Scenario: Library installed by the distribution

- **GIVEN** a Python library whose files belong to a Debian package
- **WHEN** the host is scanned
- **THEN** the library SHALL NOT be reported as an application library
- **AND** the Debian package SHALL be decided with Debian's data

#### Scenario: Malicious package

- **GIVEN** an installed npm package version that a MAL advisory without aliases names
- **WHEN** matching runs
- **THEN** the assessment SHALL be confirmed under the MAL identifier with severity critical

#### Scenario: Scan reaches a limit

- **GIVEN** a host with existing findings
- **WHEN** a scan reaches the package limit or the timeout
- **THEN** the scan SHALL be reported as partial
- **AND** no finding SHALL be resolved because of that scan

### Requirement: Vulnerable Packages Are Confirmed Whatever Their Rating

The system SHALL list every installed package or library that the fresh security
data of its distribution or ecosystem says is vulnerable as a confirmed
vulnerability, also when no fix exists. Kernel packages SHALL follow the
requirement for the running kernel. An entry that Debian rates `unimportant` is
no security problem in Debian's packages and SHALL be treated as not affected.

#### Scenario: Debian rates an issue unimportant

- **GIVEN** an installed package that Debian lists as open for a CVE, with urgency `unimportant`
- **WHEN** matching runs
- **THEN** the package SHALL NOT be listed as vulnerable to it
- **AND** a finding that exists for it SHALL be resolved as not affected

### Requirement: Confirmed Vulnerabilities Are Listed By CVE

The Software tab SHALL list each CVE of a device once, with the packages it
affects, and SHALL count CVEs. Confirmed vulnerabilities that an available update
fixes, confirmed ones without a fix, unverified ones and resolved ones SHALL be
separate lists, each with its count. The tab SHALL open on the first of them that
has entries. A list SHALL show 20 CVEs at a time and SHALL be searchable by CVE
and by package.

#### Scenario: One CVE in several packages

- **GIVEN** a host with a confirmed CVE in three packages built from one source
- **WHEN** an operator opens the Software tab
- **THEN** the CVE SHALL be one row that names the packages
- **AND** its detail SHALL show the installed and fixed version of each of them

#### Scenario: No fix is available

- **GIVEN** a host with one confirmed CVE that an update fixes and a more severe one without a fix
- **WHEN** an operator opens the Software tab
- **THEN** the list of CVEs with a fix SHALL be shown
- **AND** the other CVE SHALL be counted as having no fix yet

### Requirement: Alerts Are For Vulnerabilities That Need Action Now

The built-in alert rule for endpoint vulnerabilities SHALL open an alert for a
confirmed finding that is known to be exploited, or that is critical and has a
fix, and for no other finding. The alert SHALL open when an existing finding
starts to meet this and SHALL clear when it no longer does.

#### Scenario: Critical vulnerability without a fix

- **GIVEN** a confirmed critical vulnerability that is not known to be exploited and has no fix
- **WHEN** its finding is processed
- **THEN** no alert SHALL open

#### Scenario: Known vulnerability becomes exploited

- **GIVEN** an open finding without an alert
- **WHEN** its CVE is added to a list of known exploited vulnerabilities
- **THEN** an alert SHALL open for the finding

### Requirement: Missing Security Data Is Not Reported As A Clean Host

The Software tab SHALL NOT say that a host has no confirmed vulnerabilities
when a distribution, operating system or application ecosystem found on the host
has no complete and fresh security data. It SHALL state the reason for each of
them instead. A viewer SHALL receive only the name of the system and its state,
and the read policy of feed definitions SHALL NOT change.

#### Scenario: No security data for the distribution

- **GIVEN** a host without confirmed findings whose packages belong to a distribution without a feed
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that ServiceRadar has no security data for that distribution

#### Scenario: Feed has never completed

- **GIVEN** a host without confirmed findings whose distribution has an enabled feed that has never completed
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that the security data has not finished loading

#### Scenario: NVD feed is not configured

- **GIVEN** a Mac without confirmed findings that has Homebrew packages
- **AND** the NVD feed is turned off
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that the security data for Homebrew packages, which comes from the NVD feed, is turned off

#### Scenario: Viewer cannot read feed definitions

- **GIVEN** a user who can view the device but cannot manage integrations
- **WHEN** the user opens the Software tab
- **THEN** the confirmed section SHALL show the same text as for an operator
- **AND** the feed's address, credential reference, options and last error SHALL NOT be disclosed

#### Scenario: Host is clean

- **GIVEN** a host without confirmed findings and fresh security data for every distribution, operating system and application ecosystem on it
- **WHEN** an operator opens the Software tab
- **THEN** the confirmed section SHALL say that there are no confirmed vulnerabilities

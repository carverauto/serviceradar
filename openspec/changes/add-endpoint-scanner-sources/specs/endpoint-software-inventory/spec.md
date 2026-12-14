## ADDED Requirements

### Requirement: Application Libraries Are Reported When Enabled

The scanner add-on SHALL report the application libraries that are installed or
deployed on a Linux host, with the paths where they were found, when
`application_packages` is on. The setting SHALL be off by default. Readers for
lock files and manifests of source checkouts SHALL run only when the configuration
names them, except for ecosystems where a deployment has no other record.

The scanner SHALL replace the user's folder name in a path by `*` unless
`collect_paths` is on, and the scan SHALL state which was done.

#### Scenario: Default configuration

- **GIVEN** a scanner add-on whose configuration does not name the setting
- **WHEN** the host is scanned
- **THEN** only packages of the operating system SHALL be reported

#### Scenario: Library in a nested archive

- **GIVEN** a Java application archive that contains a library archive
- **WHEN** the host is scanned with application libraries on
- **THEN** the library SHALL be reported with its version and its path inside the archive

#### Scenario: Source checkout

- **GIVEN** a directory with a `package-lock.json` and no installed modules
- **WHEN** the host is scanned with application libraries on
- **THEN** the packages named in the lock file SHALL NOT be reported

#### Scenario: Several copies of one library

- **GIVEN** a host with two versions of one library, and one of them in two places
- **WHEN** the host is scanned with application libraries on
- **THEN** both versions SHALL be reported, each with its own paths

#### Scenario: Library in a user's folder

- **GIVEN** a library below `/home/user01/app` and `collect_paths` turned off
- **WHEN** the host is scanned with application libraries on
- **THEN** its path SHALL be reported below `/home/*/app`
- **AND** the scan SHALL state that user names were replaced

#### Scenario: Library installed by the distribution

- **GIVEN** a Python library whose files belong to a Debian package
- **WHEN** the host is scanned with application libraries on
- **THEN** the library SHALL NOT be reported as an application library

### Requirement: The Library Search Cannot Withhold System Packages

The search for application libraries SHALL run in a process of its own with the
lowest priority and with its own time and memory limits. The packages of the
operating system SHALL be reported whatever ends that process.

#### Scenario: Search does not finish

- **GIVEN** a host whose libraries were reported before
- **WHEN** the search reaches a limit or crashes
- **THEN** the packages of the operating system SHALL be reported as complete
- **AND** the libraries of the previous scan SHALL be kept
- **AND** the source diagnostics SHALL say what happened

#### Scenario: Known libraries do not fit next to the system packages

- **GIVEN** a search that did not finish
- **WHEN** the packages of the operating system and the libraries of the previous scan exceed `max_packages` or one record
- **THEN** the packages of the operating system SHALL be reported
- **AND** the libraries SHALL be reported without paths, or left out when that is not enough
- **AND** the source diagnostics SHALL say which was done

#### Scenario: Unreadable file

- **GIVEN** a file that its reader cannot parse
- **WHEN** the host is scanned with application libraries on
- **THEN** the other files SHALL be read
- **AND** the source diagnostics SHALL say how many files could not be read

### Requirement: Installed And Running Kernels Are Reported

The scanner add-on SHALL mark every package that contains a kernel image with the
release of that kernel. It SHALL report a kernel in `/boot` that no installed
package contains as a package of its own, and only when the file lists of all
package databases could be read. Every report SHALL carry the release of the
running kernel, and core SHALL store it with the current scan of the host.

#### Scenario: Host is restarted

- **GIVEN** a host whose packages did not change since the last scan
- **WHEN** the host is restarted with another installed kernel and reports again
- **THEN** the current scan of the host SHALL have the new running kernel

#### Scenario: Stored full scan is delivered again

- **GIVEN** a host that reported a new running kernel
- **WHEN** a stored full scan from before the restart is delivered again
- **THEN** the current scan of the host SHALL keep the new running kernel

#### Scenario: Two versions of one kernel package

- **GIVEN** a host with two installed versions of the rpm `kernel-core`
- **WHEN** the host is scanned
- **THEN** each version SHALL be reported with the release of its own kernel

#### Scenario: Container

- **GIVEN** a scanner that runs in a container
- **WHEN** the container is scanned
- **THEN** the report SHALL carry an empty release

### Requirement: The Agent Reports macOS And Windows Software

The agent SHALL report the version of macOS, Homebrew formulas and installed
applications on a Mac, and the product and full build of Windows on a Windows
host. It SHALL report the folder of an application only when `collect_paths` is
on, because it can contain a user's name.

#### Scenario: Application cannot be read

- **GIVEN** a Mac with an application whose property list cannot be read
- **WHEN** the agent scans the host
- **THEN** the other applications SHALL be reported
- **AND** the source diagnostics SHALL say how many could not be read

#### Scenario: Windows host

- **GIVEN** a Windows 11 host
- **WHEN** the agent scans the host
- **THEN** it SHALL report the release of Windows and the build with its update revision

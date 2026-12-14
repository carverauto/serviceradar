## ADDED Requirements

### Requirement: Security Data Is Loaded By Default

The system SHALL load the following security data with built-in feeds that need
no credential and are enabled by default:

- the data published for Debian, RHEL, AlmaLinux, Rocky Linux, SUSE, openSUSE,
  Azure Linux, Alpine and Windows;
- the SOFA feed for macOS;
- the OSV `Linux` ecosystem for kernels that no package provides;
- the OSV ecosystems PyPI, npm, Maven, Go, crates.io, RubyGems, Packagist, NuGet,
  Hex, Hackage, CRAN, Julia and VSCode.

It SHALL store one record per feed, namespace, release and package name, holding
one entry per CVE with its status and version information. An application
ecosystem SHALL be its own namespace without a release. A distribution advisory
without a CVE identifier SHALL be skipped and counted. An application advisory
without one SHALL be kept under its own identifier.

Every OSV feed SHALL leave out an advisory that is marked withdrawn before it
groups advisories or builds entries.

Application advisories for the same package that are linked by an identifier or
alias, in either direction and through other advisories, SHALL be one group. The
group SHALL be stored once for each CVE that any of them names, or once under one
identifier when none does. Each entry SHALL keep the ranges and version lists of
the whole group and its highest severity.

#### Scenario: Operator disabled a feed

- **GIVEN** an operator disabled a built-in feed
- **WHEN** the platform restarts or is upgraded
- **THEN** the feed SHALL stay disabled

#### Scenario: Unchanged export writes nothing

- **GIVEN** a complete load of an export
- **WHEN** the same entries are loaded again with a later publication time
- **THEN** no record SHALL be written

#### Scenario: Entry is withdrawn

- **GIVEN** a loaded record that contains a CVE
- **WHEN** a later complete export no longer lists that CVE for the package
- **THEN** the record SHALL no longer contain it

#### Scenario: OSV advisory is marked withdrawn

- **GIVEN** an OSV export of a distribution, of `Linux` or of an application ecosystem
- **AND** an advisory in it that has a withdrawn time and still lists affected versions
- **WHEN** the feed runs
- **THEN** no record SHALL contain an entry from that advisory

#### Scenario: Withdrawn advisory is linked to an active one

- **GIVEN** a withdrawn MAL advisory that shares an alias with an active GHSA advisory for the same package
- **WHEN** the feed runs
- **THEN** the entry SHALL have only the ranges, CVEs and severity of the active advisory

#### Scenario: Release is missing from an export

- **GIVEN** stored records for a release
- **WHEN** a later complete export does not list that release
- **THEN** its records SHALL be kept
- **AND** they SHALL stay in use while the feed completes

#### Scenario: Application advisory has no CVE

- **GIVEN** a PyPI advisory that has a GHSA identifier and no CVE
- **WHEN** the feed runs
- **THEN** the package's record SHALL contain an entry with the GHSA identifier

#### Scenario: Two advisories describe one problem

- **GIVEN** a PYSEC advisory that names a GHSA advisory for the same package as alias, while the GHSA advisory has no aliases
- **AND** neither has a CVE, and they list different affected ranges
- **WHEN** the feed runs
- **THEN** the record SHALL contain one entry with the GHSA identifier
- **AND** a version inside either range SHALL be affected

#### Scenario: Only one of two linked advisories has the CVE

- **GIVEN** a GHSA advisory with a CVE in its aliases, and a PYSEC advisory for the same package that names only the GHSA advisory
- **WHEN** the feed runs
- **THEN** the record SHALL contain one entry, with the CVE
- **AND** it SHALL keep the ranges of both advisories

#### Scenario: Malicious package advisory names another advisory

- **GIVEN** a MAL advisory that names a GHSA advisory for the same package as alias, and neither has a CVE
- **WHEN** the feed runs
- **THEN** the record SHALL contain one entry with the GHSA identifier and severity critical

#### Scenario: One advisory names several CVEs

- **GIVEN** an application advisory with two CVEs in its aliases
- **WHEN** the feed runs
- **THEN** the record SHALL contain one entry for each CVE

#### Scenario: Two fixes for one CVE

- **GIVEN** a Red Hat export with a general fix and an extended support fix for the same package, major release and CVE
- **WHEN** the feed runs
- **THEN** the record SHALL contain one entry for that CVE with both ranges

#### Scenario: Changed record reaches its devices

- **GIVEN** a device with an installed package that does not name a source package
- **WHEN** a load changes the record that decides for that package
- **THEN** the device SHALL be queued for matching in the same transaction

#### Scenario: Run is cut off

- **GIVEN** a complete load of an export
- **WHEN** the next run stops before it completes
- **THEN** every record SHALL stay as the complete load left it

#### Scenario: Export has an unexpected shape

- **GIVEN** an export that contains an unknown status or lacks a required field
- **WHEN** the feed runs
- **THEN** the run SHALL fail with the reason
- **AND** the last complete data SHALL stay in use

#### Scenario: Release shrinks

- **GIVEN** a stored release with 5,000 packages
- **WHEN** an export lists that release with 4,400 packages
- **THEN** the run SHALL fail, because more than the larger of 100 packages and 10% is missing
- **AND** the last complete data SHALL stay in use

#### Scenario: Export is empty

- **GIVEN** stored records of a feed, with or without releases
- **WHEN** an export lists no package at all
- **THEN** the run SHALL fail and SHALL NOT count as a completed run
- **AND** the last complete data SHALL stay in use

#### Scenario: Operator accepts a smaller export

- **GIVEN** a run that failed because a release shrank or the export was empty
- **WHEN** the operator runs the feed with the override for a contracted snapshot
- **THEN** the export SHALL be loaded

### Requirement: Overdue Advisory Feeds Are Reported

The system SHALL treat an enabled feed as overdue when it has not completed a
run for three refresh intervals, counted from when it was enabled if it has
never completed. It SHALL show the overdue state on the feeds page and SHALL
record one event when a feed becomes overdue and one when it completes again.

#### Scenario: Feed never completes

- **GIVEN** a feed was enabled more than three refresh intervals ago and every run has failed or been cut off
- **WHEN** feed health is evaluated
- **THEN** the feeds page SHALL show the feed as overdue and never completed
- **AND** one event SHALL be recorded for this overdue period

#### Scenario: Feed recovers

- **GIVEN** an overdue feed
- **WHEN** a run completes
- **THEN** the overdue state SHALL clear
- **AND** one recovery event SHALL be recorded

#### Scenario: Disabled feed

- **GIVEN** an operator disabled a feed
- **WHEN** feed health is evaluated
- **THEN** the feed SHALL NOT be reported as overdue

## MODIFIED Requirements

### Requirement: Ubuntu OSV Advisories Retain Distro-Native Package Semantics

The system SHALL acquire the public Ubuntu OSV tree and Ubuntu VEX tree as one
validator-pinned atomic Canonical publication pair and normalize
CVE aliases, Ubuntu ecosystem and release, source package identity, binary
package mappings, architecture/scope, explicit affected versions, ecosystem
ranges, fixed versions, publication timestamps, references, and provenance into
provider-neutral package assertions that reference shared immutable normalized
product sets. The system SHALL emit one OSV assertion per affected entry rather
than one assertion per binary or affected version.

#### Scenario: Source package expands to affected binaries

- **GIVEN** an Ubuntu OSV affected entry names source package `curl` and lists `curl`, `libcurl3t64-gnutls`, and `libcurl4t64` binaries
- **WHEN** the record is normalized
- **THEN** one assertion SHALL retain the scalar OSV affected-version and fixed-range semantics
- **AND** its referenced global product set SHALL retain the shared source identity and every exact binary name-version pair

#### Scenario: Withdrawn OSV loses affected authority

- **GIVEN** a valid Ubuntu OSV document is marked withdrawn
- **WHEN** the document is normalized in a complete paired generation
- **THEN** its advisory source presence and withdrawal provenance SHALL remain queryable
- **AND** it SHALL produce zero current OSV affected assertions regardless of stale affected or binary fields in the document

#### Scenario: Full Ubuntu version is compared natively

- **GIVEN** an Ubuntu assertion with a fixed dpkg version and an installed Ubuntu package version
- **WHEN** applicability is evaluated
- **THEN** comparison SHALL use the full Debian version algorithm including epoch, upstream version, Debian revision, digit runs, and tilde ordering
- **AND** it SHALL NOT use semantic versioning, lexical ordering, or an upstream-only version

#### Scenario: Same upstream package on another distro is isolated

- **GIVEN** an Ubuntu assertion for a package and release
- **AND** an installed package has Debian or another namespace/release identity
- **WHEN** applicability is evaluated
- **THEN** the Ubuntu assertion SHALL be out of scope
- **AND** it SHALL neither confirm nor suppress the other distro's package
- **AND** the only exception SHALL be a Proxmox VE kernel package whose changelog names the Ubuntu kernel version it is built from, which SHALL be evaluated as that version of source package `linux` in the Ubuntu release that first shipped the kernel series

#### Scenario: Atomic Ubuntu feed runs without credentials

- **GIVEN** the Ubuntu OSV+VEX feed is enabled and its staging volume and egress are available
- **WHEN** its core schedule or Run now action fires
- **THEN** core SHALL acquire, validate, parse, and load both public evidence trees without an agent assignment or provider credential
- **AND** neither evidence tree SHALL become authoritative unless both complete in the same generation
- **AND** feed status SHALL report generation, per-tree counts and validation, last success, and failure details through the existing feed-management surface

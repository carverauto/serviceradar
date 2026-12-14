## ADDED Requirements

### Requirement: Distribution Security Data Is Loaded By Default

The system SHALL load the security data published for Debian, RHEL, AlmaLinux,
Rocky Linux, SUSE, openSUSE, Azure Linux, Alpine and Windows with built-in feeds
that need no credential and are enabled by default. It SHALL store one record
per feed, namespace, release and package name, holding the status and fixed
version of each CVE. An entry without a CVE identifier SHALL be skipped and
counted.

#### Scenario: Operator disabled a feed

- **GIVEN** an operator disabled a built-in distribution feed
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

#### Scenario: Run is cut off

- **GIVEN** a complete load of an export
- **WHEN** the next run stops before it completes
- **THEN** every record SHALL stay as the complete load left it

#### Scenario: Export has an unexpected shape

- **GIVEN** an export that contains an unknown status, lacks a required field, or yields at least 10% fewer records than the last complete load
- **WHEN** the feed runs
- **THEN** the run SHALL fail with the reason
- **AND** the last complete data SHALL stay in use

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

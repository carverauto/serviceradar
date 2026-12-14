## ADDED Requirements

### Requirement: Debian Security Tracker Data Is Loaded As Package Assertions

The system SHALL load the public Debian Security Tracker export as a built-in
feed that needs no credential. It SHALL store one scalar assertion per source
package, CVE and Debian release, with the disposition, the fixed version and
Debian's urgency. The export SHALL be read one source package at a time. An
entry without a CVE identifier SHALL be skipped and counted.

#### Scenario: Release is fixed at a version

- **GIVEN** an export entry with status `resolved` and fixed version `1:4.2-3+deb12u2` for `bookworm`
- **WHEN** the entry is normalized
- **THEN** its assertion SHALL cover every version below `1:4.2-3+deb12u2` for `bookworm`
- **AND** it SHALL keep that version as the fixed version

#### Scenario: Release is not affected

- **GIVEN** an export entry with status `resolved` and fixed version `0`
- **WHEN** the entry is normalized
- **THEN** its assertion SHALL have the disposition `not_affected`

#### Scenario: No fix exists

- **GIVEN** an export entry with status `open`
- **WHEN** the entry is normalized
- **THEN** its assertion SHALL have the disposition `affected` and no fixed version
- **AND** it SHALL keep Debian's stated reason for not planning an update, if any

#### Scenario: Debian has not decided

- **GIVEN** an export entry with status `undetermined`
- **WHEN** the entry is normalized
- **THEN** its assertion SHALL have the disposition `under_investigation`

#### Scenario: Unchanged export writes nothing

- **GIVEN** a complete load of an export
- **WHEN** the same entries are loaded again with different `repositories` values and a later publication time
- **THEN** no advisory, assertion or assertion history row SHALL be written

#### Scenario: Export has an unexpected shape

- **GIVEN** an export that contains an unknown status, lacks a required field, or holds at least 10% fewer entries than the last complete load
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

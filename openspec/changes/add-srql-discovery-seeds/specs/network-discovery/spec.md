## ADDED Requirements

### Requirement: Manual and SRQL discovery seeds
The system SHALL let an authorized operator save manual seeds, one SRQL target query, or both on the same mapper job.

#### Scenario: Existing list remains editable
- **GIVEN** a job with IP addresses, networks or hostnames
- **WHEN** an operator edits or runs it without a query
- **THEN** the existing seed, schedule, controller and recursion behavior is preserved

#### Scenario: Return to any collector
- **GIVEN** a job assigned to one collector
- **WHEN** an operator selects any agent in the partition and saves
- **THEN** the assignment is cleared

#### Scenario: Add or clear a query
- **WHEN** an operator adds a device or agent selector and reopens the job
- **THEN** the editor shows the saved query separately from the manual entries
- **AND** clearing it removes the selector without changing unrelated options or credential bindings
- **AND** the job list identifies the source of the seeds

#### Scenario: Clear the query of an enabled job without usable seeds
- **WHEN** an operator removes the query from an enabled job that has no manual IP address or network
- **THEN** the write is rejected and the saved job and seed rows stay unchanged

#### Scenario: Enable a paused job without a query
- **WHEN** an operator enables a disabled job that has no query and no manual IP address or network, or has an interval, timeout, concurrency or retry count the collector rejects
- **THEN** the write is rejected with an explanation and the job stays disabled

#### Scenario: Interval precision
- **GIVEN** a manual job with a positive interval that is not a whole number of seconds
- **WHEN** an operator pauses and enables it again
- **THEN** the job returns to its local timer
- **AND** adding a query requires a whole-second interval

#### Scenario: Unchanged manual entries
- **WHEN** an operator without permission to delete seeds edits the query and keeps the manual list
- **THEN** the edit succeeds and the existing seed rows are retained

#### Scenario: Reorder manual entries
- **WHEN** an operator reorders, inserts or removes manual entries
- **THEN** the editor and the collector use the submitted order
- **AND** a removed entry does not return

#### Scenario: Invalid query
- **WHEN** a selector fails validation, targets an unsupported entity, names more than one entity or contains a result control forbidden for target queries
- **THEN** the editor explains the problem and the write is rejected without changing the saved job or seed rows

#### Scenario: Job changed in another tab
- **WHEN** an operator saves a job after its execution settings, manual entries or controllers changed elsewhere
- **THEN** the save is refused with a request to reload, and the stored job, entries and controllers stay unchanged
- **AND** a run status recorded in the meantime does not refuse the save

### Requirement: Discovery seed resolution and preview
The system SHALL use the same scoped resolver for preview, scheduled runs and Run now, taking the union of manual entries and all eligible matches.

#### Scenario: Select devices and deduplicate
- **GIVEN** a manual address and a device query with matches on multiple pages
- **WHEN** an operator previews the unsaved inputs
- **THEN** the preview reports the distinct seed count, a bounded sample, duplicate counts and exclusion reasons without writing configuration or starting discovery
- **AND** equivalent IP literals contribute one seed
- **AND** the query adds only usable, unambiguous primary addresses of active inventory devices in the job partition
- **AND** skips the broadcast address of a subnet known for the device

#### Scenario: Select agent hosts
- **GIVEN** a query such as `in:agents status:connected`
- **WHEN** a matched agent reports a different address from its linked device
- **THEN** the resolver uses the device's eligible inventory address
- **AND** skips superseded agents and missing, deleted, inactive or out-of-partition devices
- **AND** leaves the collector assignment independent of the query

#### Scenario: Membership changes
- **GIVEN** a saved selector whose matching devices change between executions
- **WHEN** the job next runs on its schedule or by Run now
- **THEN** it uses the current selection without a save or agent restart
- **AND** query results never become persistent manual seeds

#### Scenario: No matches
- **WHEN** resolution succeeds and adds no targets
- **THEN** the job runs the manual list if present
- **AND** an empty combined selection reports no targets and issues no mapper command

#### Scenario: Resolution fails
- **WHEN** a query page, inventory lookup or command size check fails
- **OR** the job, its manual seeds, its controllers or an execution setting change during resolution
- **THEN** the run reports an actionable failure without dispatching stale, partial or default targets
- **AND** later runs and other jobs remain eligible to execute

#### Scenario: Selection too large to report
- **WHEN** the collector's result for the distinct manual and matched seeds would exceed 64 KiB
- **THEN** preview, save and both run paths explain the limit
- **AND** no command is sent and no seed is dropped
- **AND** a direct write that saves the query or enables the job is rejected

### Requirement: Query-driven discovery scope
The system SHALL apply the existing mapper assignment, credentials, discovery type, controller and recursive discovery settings to query-driven runs.

#### Scenario: Scoped target with different credentials
- **GIVEN** a collector with a job credential and a device with its own eligible SNMP rule
- **WHEN** the device is selected through a query
- **THEN** the same per-device credential precedence applies as with an explicit seed
- **AND** an equivalent spelling of the device address in the manual list does not change that precedence
- **AND** no query preview or run command exposes credential material

#### Scenario: Address ownership changes
- **WHEN** a confirmed alias changes for an address that a manual seed spells differently or a query can select
- **THEN** the affected collectors receive recompiled credentials

#### Scenario: API-only run
- **WHEN** a query selects devices for a job that does not use SNMP
- **THEN** the run adds no SNMP credentials for those devices to the collector

#### Scenario: Explicit sweep promotion
- **WHEN** a sweep promotes specific addresses into a job that also has a query
- **THEN** that promotion starts from just the promoted addresses
- **AND** its cooldown ends when the job's scheduled interval has elapsed

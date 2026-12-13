## ADDED Requirements

### Requirement: Single scheduler for query-driven mapper jobs
Core SHALL schedule query-driven mapper jobs once per interval and deliver the resolved seeds to one eligible collector through the existing mapper command.

#### Scenario: Named job without a local timer
- **GIVEN** an enabled query job and an ordinary manual job on the same agent
- **WHEN** the mapper config loads
- **THEN** the query job is available for command execution without an automatic local start or ticker
- **AND** the manual job continues to follow its configured interval
- **AND** the mapper configuration excludes the SRQL expression

#### Scenario: Change the schedule or source
- **WHEN** a query job is edited, disabled, deleted or loses its query
- **THEN** queued work rechecks the current definition and does not execute an obsolete schedule
- **AND** a job restored to manual-only operation returns to the local schedule

#### Scenario: Recover after an interruption
- **WHEN** another core instance starts or a due dispatch fails
- **THEN** an enabled query job retains a single recurring schedule
- **AND** a later run evaluates the current query again

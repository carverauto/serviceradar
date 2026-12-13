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

#### Scenario: Collector session changes during dispatch
- **WHEN** the control session that received the resolved configuration is replaced before the command is sent
- **THEN** the command is refused and no other session receives it

#### Scenario: Job changes while its configuration is generated
- **WHEN** the job is disabled, or its manual seeds, controllers or execution settings change, before the configuration is delivered
- **THEN** the run is refused and neither the configuration nor the command is sent
- **AND** no poll receives the refused configuration and no delivery is recorded

#### Scenario: Collector already holds the configuration
- **WHEN** a run resolves to the configuration version the collector runs
- **THEN** the run proceeds without recording another delivery

#### Scenario: Deferred configuration on the collector
- **GIVEN** a collector that applied the mapper section of a version it has not committed
- **WHEN** a run needs the committed configuration and the gateway does not send it again
- **THEN** the collector restores the committed mapper section and starts the run
- **AND** a change limited to target credentials does not restart its timers

#### Scenario: Dispatch takes time
- **WHEN** a scheduled dispatch takes part of an interval or longer than one
- **THEN** the next run keeps the original schedule
- **AND** slots that passed are skipped without extra runs

#### Scenario: Agent registry does not answer
- **WHEN** no agent registry host answers for an assigned or unassigned job, either when its collector is selected or when its command is sent
- **THEN** Run now and the scheduled run report the registry as unavailable instead of an offline collector

#### Scenario: Gateway does not report deliveries
- **WHEN** an older gateway accepts a run's configuration without saying whether it sent it
- **THEN** the run proceeds and no delivery or credential use is recorded

#### Scenario: Assigned collector cannot run discovery
- **WHEN** the assigned collector is online without the mapper capability
- **THEN** Run now and the scheduled run report the missing capability

#### Scenario: A poll replaced the pushed configuration
- **GIVEN** a session that pushed one configuration, acknowledged or not, and an agent that now reports another from its poll
- **WHEN** a run needs the first configuration again
- **THEN** the session sends it again and the delivery is recorded

#### Scenario: Configuration fetch fails after a deferred apply
- **GIVEN** a collector that runs the mapper section of a configuration whose commit is deferred
- **WHEN** its poll fails or reports no change
- **THEN** it keeps that section and does not restart the earlier schedule
- **AND** a full answer with the committed configuration restores it

#### Scenario: Configuration changes during dispatch
- **WHEN** another mapper configuration becomes active on the collector before the run command is handled
- **THEN** the collector refuses the run and reports that the configuration changed
- **AND** a command that names no configuration still runs

#### Scenario: Overlapping runs on one collector
- **WHEN** two query jobs are dispatched to the same collector at the same time
- **THEN** each run starts with the configuration that was resolved for it

#### Scenario: Run that was not dispatched
- **WHEN** a scheduled run ends without sending a command
- **THEN** the job shows the error and its last run time stays unchanged
- **AND** the sweep promotion cooldown is not extended

### Requirement: In-place target credential refresh
The collector SHALL apply a mapper configuration that differs only in per-target credentials without restarting schedules or affecting work in progress.

#### Scenario: Membership changes the delivered credentials
- **GIVEN** a running manual job and a query job on the same collector
- **WHEN** a configuration arrives that differs only in per-target credentials
- **THEN** the manual job neither starts early nor loses its next deadline
- **AND** later timed and command runs use the new credentials
- **AND** queued and running work keeps the credentials it started with

#### Scenario: Stored rows are read in another order
- **WHEN** the same jobs, seeds and controllers are compiled again after their rows were rewritten
- **THEN** the compiled configuration is identical

#### Scenario: Another setting changes
- **WHEN** a configuration changes any other mapper setting
- **THEN** the collector restarts its mapper engine with the new configuration

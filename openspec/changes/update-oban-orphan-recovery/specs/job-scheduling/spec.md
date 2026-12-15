## ADDED Requirements
### Requirement: System-wide Oban orphan recovery
The system MUST recover Oban jobs that remain in `executing` beyond a configured stale threshold across all queues and workers, without requiring each subsystem to register a bespoke reaper.

#### Scenario: Orphaned executing job is recovered
- **GIVEN** an Oban job remains in `executing` after its owning node exits or loses execution state
- **WHEN** the configured stale threshold elapses and orphan recovery runs
- **THEN** the job SHALL be transitioned out of `executing`
- **AND** future scheduled or manual enqueue attempts SHALL NOT remain blocked solely by that stale executing row

#### Scenario: Exhausted orphaned job is discarded
- **GIVEN** an orphaned Oban job has reached its maximum attempts
- **WHEN** system-wide orphan recovery processes the job
- **THEN** the job SHALL be marked `discarded`
- **AND** the discard SHALL be visible through Oban job history or telemetry

#### Scenario: Recovery threshold is configurable
- **GIVEN** an operator sets the stale recovery threshold in deployment configuration
- **WHEN** the Oban coordinator starts
- **THEN** orphan recovery SHALL use the configured threshold
- **AND** the threshold SHALL never be shorter than the longest time limit of a job

### Requirement: Jobs of a server that is gone are rescued within minutes
The system MUST return the jobs a server was running to the queue when that server stops or disappears. It MUST decide this from the state of the server and not from the age of the job, unless the server ran a version that records no state, and the rescue MUST NOT depend on a free queue slot.

#### Scenario: Server stops
- **GIVEN** a job is still running when its server has used up the shutdown grace period
- **WHEN** the job runner of that server has stopped
- **THEN** the job SHALL return to `available` without using up an attempt

#### Scenario: Server disappears
- **GIVEN** the heartbeat of a server is older than two minutes, or the server started again after the job was taken
- **WHEN** another server checks for lost servers
- **THEN** the job SHALL return to `available` with its attempt used up, or be `discarded` when that was the last one

#### Scenario: Server of an older version
- **GIVEN** a server that never wrote a heartbeat took a job more than an hour ago
- **WHEN** another server checks for lost servers
- **THEN** the job SHALL be rescued like that of a server that disappeared

#### Scenario: Long job of a live server
- **GIVEN** a job has been running for hours within its time limit and its server writes heartbeats
- **WHEN** servers check for lost servers
- **THEN** the job SHALL be left alone

#### Scenario: Every queue slot is busy
- **GIVEN** running jobs occupy every slot of a queue
- **WHEN** a job of a lost server belongs to that queue
- **THEN** it SHALL be rescued all the same

### Requirement: Every job has a time limit
The system MUST stop every job that exceeds its time limit, including jobs whose worker states none, and record the run as a failed attempt with that reason.

#### Scenario: Job hangs
- **GIVEN** a job does not finish within its time limit
- **WHEN** the limit passes
- **THEN** its process SHALL be stopped and the next job of the queue SHALL start

### Requirement: Recurring jobs do not stop silently
The system MUST schedule a self-scheduling job again when its chain of runs was broken, and MUST report recurring jobs that stop completing or keep being interrupted.

#### Scenario: Chain is broken
- **GIVEN** the last run of a self-scheduling job was discarded, cancelled or lost
- **WHEN** the system keeps running
- **THEN** the job SHALL be scheduled again without a restart

#### Scenario: Recurring job stops completing
- **GIVEN** a recurring job has not completed for three of its intervals
- **WHEN** the job health is checked
- **THEN** one event and one alert SHALL be raised for the episode
- **AND** the alert SHALL be resolved when the job completes again

### Requirement: web-ng schedules its own recurring jobs
The system MUST run the recurring jobs that web-ng owns at the times of their configured cron expressions, although web-ng never leads the Oban cluster. An invalid expression MUST stop the start of web-ng with a message that names the setting.

#### Scenario: Enabled job on several web-ng servers
- **GIVEN** a recurring web-ng job is enabled and several web-ng servers run
- **WHEN** a time of its cron expression comes
- **THEN** exactly one run SHALL be enqueued

#### Scenario: Disabled job
- **GIVEN** a recurring web-ng job is disabled
- **WHEN** web-ng runs
- **THEN** no run of it SHALL be scheduled

#### Scenario: Job never completed
- **GIVEN** an enabled web-ng job has not completed since it was first scheduled
- **WHEN** three of its scheduled times have passed
- **THEN** it SHALL be reported like any recurring job that stops completing

### Requirement: Late dashboard reports are sent at most once
The system MUST send at most one report for a schedule whose due times passed while reports were not scanned, and MUST NOT send one for a due time that passed more than six hours earlier.

#### Scenario: Several due times passed
- **GIVEN** a schedule that is due every minute was not scanned for half an hour
- **WHEN** the scan runs again
- **THEN** one report SHALL be sent and the schedule SHALL continue from the present

#### Scenario: Schedule overdue for weeks
- **GIVEN** a schedule has been due for weeks without a scan
- **WHEN** the first scan runs
- **THEN** no report SHALL be sent at once
- **AND** the next report SHALL be due at the next regular time of the schedule

### Requirement: Manual enqueue paths do not report false success on stale conflicts
Manual job enqueue workflows MUST NOT report that a job was queued when Oban only returned a stale `executing` uniqueness conflict that could not be cleared.

#### Scenario: Stale conflict is cleared and enqueue retries
- **GIVEN** a manual enqueue attempt receives an Oban conflict for a stale `executing` job
- **WHEN** the stale conflict can be cleared synchronously
- **THEN** the enqueue workflow SHALL retry once
- **AND** the user-facing result SHALL reflect the retried enqueue result

#### Scenario: Stale conflict cannot be cleared
- **GIVEN** a manual enqueue attempt receives an Oban conflict for a stale `executing` job
- **WHEN** the stale conflict cannot be cleared synchronously
- **THEN** the enqueue workflow SHALL return an explicit error
- **AND** the UI or caller SHALL NOT claim that a new run was queued

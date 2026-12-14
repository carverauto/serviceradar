# Spec Deltas: fix-sweep-lease-reissue-stall — job-scheduling

## ADDED Requirements

### Requirement: Sub-hourly cron workers use unbounded pending-state uniqueness

Every cron worker scheduled more often than hourly MUST declare uniqueness
over pending states with no period (`period: :infinity`,
`states: [:available, :scheduled]`) so a slow or orphaned run can neither
admit a duplicate tick nor block later ticks on an `executing` row.

#### Scenario: Slow lease pass admits no duplicate tick

- **GIVEN** a `LeasePassWorker` run still executing past the next `*/5` tick
- **WHEN** the scheduler fires the next tick
- **THEN** no second `LeasePassWorker` row SHALL be enqueued while a pending
  tick exists.

#### Scenario: Orphan executing row blocks no tick

- **GIVEN** a `LeasePassWorker` row left `executing` by a dead pod
- **WHEN** the scheduler fires later ticks
- **THEN** new ticks SHALL still enqueue because uniqueness covers only
  pending states.

### Requirement: Long maintenance workers have a bounded execution timeout

A worker that can hold a whole maintenance queue slot for minutes MUST declare
an execution timeout comfortably above its measured post-fix run time, so no
run parks a slot indefinitely. A timed-out run MUST end in a terminal row and
MUST leave no `executing` row for the age rescue; locks release on death and
the next scheduled tick picks the work up.

#### Scenario: Timed-out lease pass leaves no orphan

- **GIVEN** a `LeasePassWorker` run exceeding its timeout
- **WHEN** Oban ends the run
- **THEN** the row SHALL NOT remain `executing`
- **AND** partial delivery state SHALL resume cleanly on the next tick
  (evidence replay idempotency, unacknowledged pushes replaced).

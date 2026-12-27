## ADDED Requirements

### Requirement: Built-in GitHub Alerts Solution Pack
The catalog SHALL ship io.serviceradar.github-alerts offline as a format 1 rules-only pack with two managed stateful_alert_rule templates using signal event and install_state paused.

#### Scenario: Install without granting ingress or paging rights
- **WHEN** an operator with catalog.packs.install installs the pack
- **THEN** preview identifies both subscriptions and coverage of all verified GitHub endpoints, and both rules start disabled
- **AND** installation creates no endpoint, listener, credential, notification channel or check
- **AND** enabling either rule requires observability.rules.update and an explicit operator action

#### Scenario: Safe upgrades and removal
- **WHEN** the pack is upgraded, exported or removed
- **THEN** upgrades preserve paused state, operator overrides and detached or diverged rules under managed provenance safeguards
- **AND** exports contain no local endpoint IDs, credential bindings or secrets
- **AND** removal withdraws managed rules without altering detached rules, receivers or historical events

### Requirement: GitHub incident grouping and recovery
The GitHub pack SHALL match verified GitHub provider events with populated grouping fields and resolve only the matching group on a newer successful result.

#### Scenario: Failed deployment
- **WHEN** an enabled deployment rule receives deployment_status failure or error
- **THEN** it opens a high severity incident grouped by endpoint_id, repository_id and environment
- **AND** a newer success in that group resolves it while pending, another environment or a stale success does not

#### Scenario: Workflow branch health
- **WHEN** an enabled workflow rule receives workflow_run completed with conclusion failure or timed_out
- **THEN** it opens a warning severity incident grouped by endpoint_id, repository_id, workflow_id and head_branch
- **AND** a newer successful run on that branch resolves it while cancellation or a different branch does not

#### Scenario: Delayed or incomplete data
- **WHEN** a failure predates an already processed success, lacks a required group field or came from a different provider
- **THEN** it cannot open a GitHub incident
- **AND** missing group fields are diagnosable without falling back to a global group

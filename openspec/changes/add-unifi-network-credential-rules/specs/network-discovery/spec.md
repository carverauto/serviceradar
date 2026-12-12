## ADDED Requirements

### Requirement: UniFi Network controller credential selection
The mapper SHALL use the unified UniFi Network provider for new API keys. The job editor SHALL link to central management and offer reusable Network credentials or scoped rules without exposing raw key entry. Existing directly bound credentials SHALL take precedence. Otherwise the mapper SHALL select an enabled Network rule for mapper discovery matching the agent and controller target, in priority order. An unmatched legacy job SHALL continue working until migrated. A failed matched credential resolution SHALL NOT fall back to another key.

#### Scenario: Rule selects a controller
- **GIVEN** an unbound controller and an enabled rule for its agent and target
- **WHEN** mapper configuration is compiled
- **THEN** the broker resolves the matching Network API key
- **AND** Protect credentials and rules for other targets or agents are excluded

#### Scenario: Existing controller
- **GIVEN** a controller with an existing key and no matching rule
- **WHEN** an operator edits the job without changing its credential selection
- **THEN** the configured key remains usable without re-entry

### Requirement: Review credential bindings
The settings inventory SHALL allow searching credentials and rules, linking a rule to its credential, and starting a rule with a compatible credential selected. The no-consumers filter SHALL require complete usage with no consumers or active grants. The inventory and rule controls SHALL fit their pane without horizontal scrolling.

#### Scenario: A profile directly references a credential
- **WHEN** the operator filters for credentials without consumers
- **THEN** a credential referenced by a profile is excluded even when it has no rules
- **AND** unavailable usage never qualifies a credential for the filter

#### Scenario: Changing the authentication method
- **WHEN** the operator starts a rule from a credential and selects an incompatible method
- **THEN** the previous selection clears and cannot be saved under the new method

### Requirement: Resolve explicit seed aliases
The mapper SHALL apply device-scoped SNMP credentials to confirmed IP aliases of that device explicitly seeded within the mapper partition.

#### Scenario: A router is polled on a secondary address
- **WHEN** an agent has a matching device rule and an explicit seed is a confirmed alias
- **THEN** the seed uses the matching rule and another agent does not inherit it

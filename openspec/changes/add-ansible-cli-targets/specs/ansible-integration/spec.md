## ADDED Requirements

### Requirement: Reviewed terminal launch
The CLI SHALL resolve exact device UIDs, use authenticated ServiceRadar routes, and require confirmation of the selected mode, playbook and targets.

#### Scenario: Selection changes
- **WHEN** SRQL or the selected group subtree resolves to different devices on confirmation
- **THEN** the CLI refuses to launch and requires a new preview

#### Scenario: User lacks launch permission
- **WHEN** the server denies prepare
- **THEN** the client exits unsuccessfully without contacting AWX

#### Scenario: Exhaustive selection
- **WHEN** either SRQL option specifies an explicit limit on agents or devices
- **THEN** the CLI rejects it before paging or mapping

#### Scenario: Confirmed launch
- **WHEN** submitting a reviewed launch or upgrade
- **THEN** the server checks launch and history read access before dispatch and rejects changed binding or host endpoints

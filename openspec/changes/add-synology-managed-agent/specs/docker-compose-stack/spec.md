## ADDED Requirements

### Requirement: Native agent option for Synology
The Synology stack builder SHALL support an opt-in fresh project with one separately supervised native agent and local authenticated release delivery.

#### Scenario: Native agent selected
- **WHEN** an operator installs a new native-mode stack and enrolls the companion
- **THEN** the project omits the bundled agent and its exclusive storage
- **AND** the companion can connect and retrieve signed artifacts with gateway certificate validation on loopback
- **AND** enrollment signing survives restarts and no additional LAN listeners are enabled implicitly

#### Scenario: Default stack
- **WHEN** the operator leaves native mode disabled
- **THEN** the stack keeps its bundled, externally managed agent and existing port defaults

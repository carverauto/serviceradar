## ADDED Requirements

### Requirement: Native agent option for Synology
The Synology stack builder SHALL support an opt-in fresh project where one separately supervised native agent handles both NAS host telemetry and local monitoring jobs with local authenticated release delivery, while preserving the default stack and existing deployments.

#### Scenario: Native agent selected
- **WHEN** an operator installs a new native-mode stack, enrolls the companion and assigns a local monitoring job
- **THEN** the project omits the bundled agent and its exclusive storage
- **AND** the single enrolled native agent runs both NAS host telemetry and the local monitoring job under one persistent identity
- **AND** the companion connects to the gateway and retrieves signed artifacts with gateway certificate validation on loopback
- **AND** enrollment signing survives restarts and no additional LAN listeners are enabled implicitly
- **AND** after a signed release update and restart, the same native identity resumes and produces fresh results for both host telemetry and the local monitoring job

#### Scenario: Default stack
- **WHEN** the operator leaves native mode disabled
- **THEN** the stack keeps its bundled, externally managed agent and existing port defaults

#### Scenario: Existing deployments preserved
- **WHEN** an operator attempts to install a native-mode stack on a host that already has an existing stack
- **THEN** the installation is refused without disturbing, migrating or taking over the existing Compose deployment or its running agents

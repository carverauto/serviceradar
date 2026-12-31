## ADDED Requirements

### Requirement: Supervised Synology agent releases
The native DSM package SHALL run the agent without elevated privileges and apply signed Linux amd64 releases through the existing Agent Releases workflow.

#### Scenario: Successful release switch
- **WHEN** an operator targets the enrolled native agent with a valid signed release of a different version
- **THEN** the supervisor starts the verified executable after activation and the same identity confirms the release through the gateway
- **AND** the activated agent produces fresh NAS host telemetry and fresh results for its assigned local monitoring jobs under that same identity
- **AND** a package restart preserves the activated version and enrollment

#### Scenario: Invalid release or incompatible installation
- **WHEN** signature or digest verification fails or another installation owns a required path
- **THEN** the package refuses the conflicting operation and preserves the previous executable and foreign files

#### Scenario: Candidate fails before confirmation
- **WHEN** a candidate crashes repeatedly or misses the activation deadline
- **THEN** the supervisor returns to the previous executable and the agent reports rollback

#### Scenario: Operator stops the package
- **WHEN** DSM requests a stop
- **THEN** the managed process stops without being relaunched and the independent Docker collector remains unaffected

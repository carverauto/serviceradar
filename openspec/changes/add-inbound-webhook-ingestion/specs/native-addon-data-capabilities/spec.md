## ADDED Requirements

### Requirement: Agent-hosted webhook receiver
The system SHALL support opt-in assignment of a supervised native webhook add-on using record-relay:v1, the central endpoint policy and the same normalized event contract without granting Wasm plugins socket access.

#### Scenario: Assigned listener
- **WHEN** an authorized operator assigns an endpoint to an eligible agent
- **THEN** only that assignment can serve it on the configured binding with scoped signing material and the same verification, source, subscription and size limits as central ingress
- **AND** Settings displays receiver health, applied configuration revision, backlog and pending changes

#### Scenario: Disconnected operation
- **WHEN** an authorized receiver loses its uplink
- **THEN** it returns 202 only after durable local append of a minimized record within the relay size limit and reports it as queued
- **AND** it refuses new deliveries on expired authorization, applied disablement or spool exhaustion

#### Scenario: Resume and drain
- **WHEN** connectivity returns and the agent relays queued records
- **THEN** the add-on releases records only after edge spool acknowledgement and the scoped core consumer verifies the source assignment before publication
- **AND** valid records are acknowledged downstream only after JetStream Events publication with original delivery identity and time
- **AND** replay after restart produces no duplicate incident and revoked assignments cannot inject events

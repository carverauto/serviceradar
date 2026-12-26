## ADDED Requirements

### Requirement: Optional read-time redaction policy
SRQL SHALL apply an optional redaction and filtering policy to the text and attribute values it returns from telemetry entities, so that the web UI, the JSON API and MCP follow one setting. The policy SHALL be a CNPG runtime setting, SHALL be disabled by default, and SHALL NOT change what is stored.

#### Scenario: The policy is disabled
- **WHEN** a query returns a log whose stored body is `login failed password=example-not-a-secret`
- **THEN** the body SHALL be returned as stored

#### Scenario: The policy is enabled
- **GIVEN** the policy is enabled with the built-in secret patterns
- **WHEN** the same log is returned through the JSON API and through MCP
- **THEN** the secret value SHALL be masked in both responses
- **AND** the stored body SHALL be unchanged

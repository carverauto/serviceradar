## ADDED Requirements

### Requirement: Explicit user CLI operation grant
The system SHALL grant `ansible.operate` only for an explicit device-code request approved by the signed-in user. The deployment MUST allow the scope at both device-code creation and token exchange. Each operation SHALL still require the normal token and account authority.

#### Scenario: Missing opt-in
- **WHEN** the scope is absent from allowed CLI scopes or an implicit default is requested
- **THEN** no ansible.operate scope is issued

#### Scenario: Opt-in withdrawn
- **WHEN** an administrator removes the scope before an approved device code is exchanged
- **THEN** the exchange returns `invalid_grant` without issuing a token or creating a CLI session

#### Scenario: Web login
- **WHEN** a PKCE request includes `ansible.operate`, alone or with other scopes
- **THEN** the consent page rejects the request without offering approval and exchange of an existing code with that scope returns `invalid_grant`

#### Scenario: Scope boundaries
- **WHEN** an operator uses the grant for template review, controller management or arbitrary API writes
- **THEN** the scope gate rejects the request

#### Scenario: Operation access
- **WHEN** a user completes device login with the grant on an opted-in deployment
- **THEN** the token can reach SRQL, exact target resolution, prepare, launch, history and weekly delegation routes subject to existing RBAC

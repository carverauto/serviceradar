## ADDED Requirements

### Requirement: Explicit user CLI operation grant
The system SHALL grant ansible.operate only when the tenant allows it and the signed-in user explicitly approves a request for it. Each operation SHALL still require the normal token and account authority.

#### Scenario: Missing opt-in
- **WHEN** the scope is absent from allowed CLI scopes or an implicit default is requested
- **THEN** no ansible.operate scope is issued

#### Scenario: Scope boundaries
- **WHEN** an operator uses the grant for template review, controller management or arbitrary API writes
- **THEN** the scope gate rejects the request

#### Scenario: Operation access
- **WHEN** a user approves the grant on an opted-in tenant
- **THEN** the token can reach SRQL, exact target resolution, prepare, launch, history and weekly delegation routes subject to existing RBAC

## ADDED Requirements

### Requirement: Optional database restriction for service logins

The Helm-managed CNPG cluster SHALL support one optional
`cnpg.databaseRestrictedGroup` for restricting ordinary network connections
by group members to the effective application database. The chart SHALL
preserve the existing transport and authentication requirements and SHALL
leave role provisioning and database grants unchanged.

#### Scenario: Group member targets the application database
- **GIVEN** a configured group and a member authorized for the application database
- **WHEN** the member connects to that database
- **THEN** the member must satisfy the same TLS, SCRAM and configured client certificate checks as other application clients

#### Scenario: Group member targets another database
- **GIVEN** a database that permits CONNECT through PUBLIC
- **WHEN** a member of the restricted group requests that other database over TLS
- **THEN** the group rejection precedes the general TLS rule and the connection is refused
- **AND** a nonmember continues to use the existing rules

#### Scenario: Restriction is absent
- **WHEN** the group is omitted or the empty string
- **THEN** the chart renders the existing authentication rules unchanged

#### Scenario: Invalid restriction
- **WHEN** the group is a non-string or an enabled restriction uses an unsupported group or database identifier
- **THEN** Helm fails rendering with an actionable field error

#### Scenario: Database name is an HBA keyword
- **WHEN** the configured application database is named "all"
- **THEN** only the database literally named "all" matches the group allow rule

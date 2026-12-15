## ADDED Requirements

### Requirement: Episode query access
The system SHALL apply the same SRQL permissions and catalog visibility to episode and transition queries as the web query endpoint.

#### Scenario: Episode query access
- **WHEN** a caller lacks permission
- **THEN** the query is denied without exposing evidence

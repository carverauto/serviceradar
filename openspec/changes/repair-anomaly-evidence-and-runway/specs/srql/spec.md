## ADDED Requirements

### Requirement: Episode and transition search
The system SHALL provide bounded anomaly_episodes and anomaly_transitions reads with device, detector and time filters.

#### Scenario: Episode and transition search
- **WHEN** a user filters by episode identity
- **THEN** only matching authorized evidence is returned

## ADDED Requirements

### Requirement: A resolved alert is kept from its end
The alert cleanup SHALL count the age of a resolved alert from the time it was resolved, and SHALL count from the time it was raised only when no resolved time exists.
Open alerts MUST NOT be deleted by the cleanup.

#### Scenario: Long outage
- **GIVEN** a retention time of 3 days and an alert raised 10 days ago
- **WHEN** a user resolves it and the cleanup runs
- **THEN** the alert can still be opened

#### Scenario: Retention time is over
- **GIVEN** a retention time of 3 days
- **WHEN** the cleanup runs and an alert was resolved 4 days ago
- **THEN** the alert is deleted

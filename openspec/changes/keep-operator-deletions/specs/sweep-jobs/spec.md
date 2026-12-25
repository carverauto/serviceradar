## ADDED Requirements

### Requirement: Sweep Jobs Report Deleted Devices They Find
A sweep job's page SHALL show how many operator-deleted devices the job has found answering and SHALL link to those devices in the "Deleted, still seen" view. The sweep results SHALL still list the answering hosts.

#### Scenario: A netblock sweep finds deleted devices
- **GIVEN** a sweep job covers `192.0.2.0/24` and finds two operator-deleted devices answering
- **WHEN** an operator opens the job
- **THEN** the page SHALL show that two deleted devices were found
- **AND** the link SHALL open the view filtered to that job

## ADDED Requirements

### Requirement: Weekly owner delegation
ServiceRadar SHALL allow an authorized user to delegate a bounded weekly run against exact reviewed group members including descendants, with current owner permissions and live binding checks.

#### Scenario: Authority contracts
- **WHEN** the owner loses permission or the binding or device membership changes
- **THEN** the schedule pauses without dispatch pending new review

#### Scenario: Previous operation unresolved
- **WHEN** the next weekly slot arrives without evidence of previous success
- **THEN** the system refuses overlapping execution

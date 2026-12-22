## ADDED Requirements

### Requirement: Forecast input freshness
The system SHALL use current per-mount history from the configured telemetry backend and distinguish observed threshold violations from predictions.

#### Scenario: Forecast input freshness
- **WHEN** history is stale or crossing predates evaluation
- **THEN** no expired future projection is published

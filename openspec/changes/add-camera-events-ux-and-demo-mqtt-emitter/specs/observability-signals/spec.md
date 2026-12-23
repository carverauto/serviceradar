## ADDED Requirements

### Requirement: Camera Event Quick Filters and Time-Window Controls on Observability Events
The Observability Events tab (`/observability/events`) SHALL provide discoverable camera-event quick filters and explicit time-window controls backed by standard SRQL query links so operators do not need to memorize `log_provider` or `log_name` tokens or guess the implicit `last_1h` SRQL window.

#### Scenario: Operator selects a camera event quick filter on the Events tab
- **GIVEN** an operator is viewing `/observability/events`
- **WHEN** the Events summary bar renders
- **THEN** quick-filter buttons are provided for `Camera Events` (`log_provider:axis-camera`), `Axis VAPIX` (`log_provider:axis-camera log_name:vapix_events`), and `Axis MQTT` (`log_provider:axis-camera log_name:mqtt_events`) alongside `All Events` and `Critical/High`
- **AND** selecting a camera quick-filter navigates via SRQL query parameters with an explicit `time:` window (defaulting to `last_24h` when the current query has no explicit `time:` token).

#### Scenario: Operator changes the Events time window without losing active filters
- **GIVEN** an operator is viewing `/observability/events` with an active filter such as `in:events log_provider:axis-camera`
- **WHEN** the operator selects a time-window pill (`1h`, `24h`, or `7d`) in the Events panel header
- **THEN** the existing filter tokens are preserved and the `time:` token is updated to `time:last_1h`, `time:last_24h`, or `time:last_7d`.

#### Scenario: Empty Events table under default 1-hour window offers one-click expansion
- **GIVEN** an operator runs an `in:events` query with no explicit `time:` token (or `time:last_1h`) and zero events match
- **WHEN** the empty state renders
- **THEN** the empty state indicates that the query only searched the last 1 hour and provides one-click buttons to expand the same query to `last_24h` or `last_7d`.

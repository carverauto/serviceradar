## ADDED Requirements

### Requirement: SRQL Documentation Covers Default Event Windows and Camera Event Queries
Published SRQL documentation under `docs/docs/` SHALL document the implicit default `last_1h` time window for `in:events`, how to filter camera events by `log_provider`, `log_name`, and `device_uid` (including `vapix_events` and `mqtt_events`), and how to query camera inventory via `in:camera_sources` / `in:cameras`.

#### Scenario: Operator looks up camera event SRQL syntax in docs
- **GIVEN** an operator reads `docs/docs/srql-language-reference.md` or `docs/docs/srql-cookbook.md`
- **WHEN** they look for camera events or why an `in:events` query omits older rows
- **THEN** the docs explicitly state the implicit `last_1h` default window on `in:events` and provide ready-to-run `in:events log_provider:axis-camera` examples for both `vapix_events` and `mqtt_events`.

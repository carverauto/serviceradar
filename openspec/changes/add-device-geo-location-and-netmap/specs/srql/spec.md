## ADDED Requirements

### Requirement: Device Geographic Fields and PostGIS Proximity Filtering
The `in:devices` SRQL entity SHALL project `location`, `latitude`, `longitude`, `site_code`, `site_name`, `location_source`, `location_pinned`, and `has_location`, and SHALL support PostGIS proximity filtering via `near:<lat>,<lon>,<radius>` using `ST_DWithin` against `platform.ocsf_devices.location`.
The SRQL catalog MUST advertise these fields (including `location_pinned`) and filter operators so dashboard authors and operators can query georeferenced devices and distinguish pinned overrides consistently across UI, API, and Dashboard SDK frames.

#### Scenario: Query devices within radius of a POP
- **GIVEN** `sr:router-a` located at `(37.7749, -122.4194)` with `location_pinned: true` and `sr:router-b` located at `(40.7128, -74.0060)`
- **WHEN** a client executes `in:devices near:37.77,-122.42,50km`
- **THEN** `sr:router-a` is returned with `location`, `latitude: 37.7749`, `longitude: -122.4194`, `location_pinned: true`, and `has_location: true`
- **AND** `sr:router-b` is excluded

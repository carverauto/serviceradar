## ADDED Requirements

### Requirement: Device Geographic Coordinates Projection and Pin Precedence
The system SHALL persist and project canonical device geographic coordinates (`latitude`, `longitude`, `site_code`, `site_name`, `location_source`, `location_pinned`) backed by `platform.ocsf_devices.location` (`geography(Point, 4326)`) and its GiST spatial index.
Coordinates MUST fall within `[-90, 90]` latitude and `[-180, 180]` longitude, and `(0.0, 0.0)` MUST be rejected as invalid. Operator-pinned coordinates (`location_pinned: true`) MUST take precedence over automated IPAM/discovery updates until the operator explicitly unpins or clears them.

#### Scenario: Manual pin preserved across IPAM sync
- **GIVEN** a router `sr:router-1` at `192.0.2.10` with operator-pinned coordinates `(37.7749, -122.4194)` and `location_pinned: true`
- **WHEN** a NetBox sync run reports site coordinates `(37.7800, -122.4100)` for `sr:router-1`
- **THEN** the device retains `(37.7749, -122.4194)` and `location_source: "manual"`
- **AND** `platform.ocsf_devices.location` remains synchronized to the pinned point

#### Scenario: Invalid or Null Island coordinates rejected
- **GIVEN** an API or sync payload specifying `(0.0, 0.0)` or `(95.0, -122.0)`
- **WHEN** the location update is validated
- **THEN** the update is rejected with a validation error and `platform.ocsf_devices.location` is not modified

### Requirement: Device Location HTTP API and Mapbox Picker UI
The system SHALL expose authenticated, RBAC-protected HTTP/JSON endpoints (`GET`, `PATCH`, `DELETE /api/v1/devices/:uid/location`) backed by a shared domain service, and SHALL embed an interactive Mapbox location picker with synchronized manual latitude and longitude inputs in the Device Details UI.
Placing or dragging a pin on the map MUST update both input fields immediately, editing either input field MUST reposition the map pin, and saving MUST persist through the shared domain service with audit logging. When Mapbox is disabled or unconfigured, the picker MUST render the token-free fallback basemap cleanly.

#### Scenario: Operator places pin on map in Device Details
- **GIVEN** an authenticated operator viewing device `sr:router-1` in Device Details
- **WHEN** the operator clicks `(51.5117, -0.0021)` on the Mapbox location picker and saves
- **THEN** the latitude and longitude input fields update to `51.5117` and `-0.0021` before submit
- **AND** saving persists `location_source: "manual"`, `location_pinned: true`, and updates `platform.ocsf_devices.location`

#### Scenario: Operator types exact coordinates manually
- **GIVEN** an authenticated operator editing device `sr:router-1` location
- **WHEN** the operator enters `40.7128` and `-74.0060` into the latitude and longitude inputs and saves
- **THEN** the map pin centers on `(40.7128, -74.0060)` and the API persists the coordinates

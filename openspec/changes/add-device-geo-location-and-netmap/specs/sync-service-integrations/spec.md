## ADDED Requirements

### Requirement: IPAM Site Geographic Coordinate Propagation
IPAM and inventory sync integrations (including NetBox and Armis) SHALL extract upstream site `latitude`, `longitude`, `site_code`, and `site_name` metadata into `sdk.DeviceLocation` when present and valid.
Integrations MUST cache site coordinate lookups per sync cycle rather than issuing per-device site requests, and MUST omit coordinates when upstream values are absent or `(0, 0)`.

#### Scenario: NetBox device inherits site coordinates
- **GIVEN** a NetBox site `lon1` with `latitude: 51.5117` and `longitude: -0.0021` linked to device `leaf-lon1-01.example.net` (`192.0.2.27`)
- **WHEN** the NetBox Wasm plugin runs discovery sync
- **THEN** the emitted device payload includes `location.site_name: "lon1"`, `location.latitude: 51.5117`, and `location.longitude: -0.0021`
- **AND** `DeviceDiscoveryIngestor` updates `platform.ocsf_devices.location` when the device is not manually pinned

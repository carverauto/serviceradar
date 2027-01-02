## ADDED Requirements

### Requirement: Built-In TryFi Pet Tracking Solution Pack and Map Dashboard
The system SHALL ship built-in Solution Pack `io.serviceradar.tryfi-pet-tracking` (`slug: "tryfi-pet-tracking"`) offline under `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/` using `pack_format_version: 1`, declaring `plugin_dependencies` on `tryfi`, an abstract `credential_slots` binding for `provider: "tryfi"`, declarative checks and `StatefulAlertRule` templates for geofence breaches, lost-dog mode, and low battery, and a bundled `@carverauto/serviceradar-dashboard-sdk` Mapbox/deck.gl dashboard package (`io.serviceradar.tryfi-pet-map`, `placement: "map"`, `route_slug: "tryfi-map"`) under `resources.dashboard_packages`.

#### Scenario: TryFi Solution Pack validates offline and stages its map dashboard without auto-enabling it
- **GIVEN** a freshly booted ServiceRadar deployment with `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/` present
- **WHEN** `ServiceRadar.Catalog.BuiltinPacks.get_pack("tryfi-pet-tracking")` or `serviceradar pack validate` validates the pack
- **THEN** the pack passes manifest, SHA-256, secret-free, check, rule, and bundled dashboard package validation
- **AND** its bundled `dashboard_packages/tryfi-map/{manifest.json,renderer.js}` requires explicit administrator approval before active route binding

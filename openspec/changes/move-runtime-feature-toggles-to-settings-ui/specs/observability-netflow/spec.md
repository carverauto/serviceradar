## ADDED Requirements

### Requirement: GeoLite City Enrichment Toggle Supports Live Reload
The system SHALL read `geolite_city_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime`, expose its toggle on `/settings/flows` and `PATCH /api/v1/settings/runtime-features/geoip` gated by `settings.netflow.manage`, and dynamically load or unload the `:geolite2_city` database in `ServiceRadar.Observability.GeoIP` when the effective value changes.
The availability gate SHALL report `available: false` when `GeoLite2-City.mmdb` is missing from the configured MMDB directory.

#### Scenario: Enabling GeoLite City loads MMDB live
- **GIVEN** `GeoLite2-City.mmdb` is present in the configured directory and `GEOLITE_CITY_ENABLED=false` at boot
- **WHEN** an operator with `settings.netflow.manage` enables `geolite_city_enabled` on `/settings/flows`
- **THEN** `GeoIP` SHALL load `:geolite2_city` via `Geolix` without restarting pods
- **AND** subsequent lookups SHALL return city-level fields when present

#### Scenario: Missing GeoLite2-City.mmdb reports unavailable
- **GIVEN** `GeoLite2-City.mmdb` is absent on disk
- **WHEN** an operator views `/settings/flows` or queries `GET /api/v1/settings/runtime-features/geoip`
- **THEN** `geolite_city_enabled` SHALL report `availability.available: false` with a missing-file reason

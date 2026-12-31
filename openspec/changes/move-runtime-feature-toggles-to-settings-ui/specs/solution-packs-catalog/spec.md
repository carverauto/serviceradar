## ADDED Requirements

### Requirement: Bumblebee Catalog Refresh Toggle Is DB-Backed
The system SHALL start `ServiceRadar.Inventory.BumblebeeCatalogScheduler` unconditionally on the coordinator and SHALL check `bumblebee_catalog_refresh_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` before executing `BumblebeeCatalogRefreshWorker`.
Controls SHALL be exposed on `/settings/catalog` and `PATCH /api/v1/settings/runtime-features/catalog_refresh` gated by `catalog.repositories.manage`.

#### Scenario: Enabling Bumblebee catalog refresh activates scheduled runs without restart
- **GIVEN** `BUMBLEBEE_CATALOG_REFRESH_ENABLED=false` at boot with no DB override
- **WHEN** an operator with `catalog.repositories.manage` enables `bumblebee_catalog_refresh_enabled` on `/settings/catalog`
- **THEN** the next scheduled `BumblebeeCatalogRefreshWorker` run SHALL proceed without restarting `core-elx`

#### Scenario: Disabling Bumblebee catalog refresh skips subsequent runs
- **WHEN** an operator disables `bumblebee_catalog_refresh_enabled`
- **THEN** subsequent scheduled `BumblebeeCatalogRefreshWorker` executions SHALL return without downloading or promoting a catalog

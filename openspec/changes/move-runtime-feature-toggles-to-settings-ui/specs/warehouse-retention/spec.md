## ADDED Requirements

### Requirement: Object Store and Dashboard Package Retention Toggles Are DB-Backed
The system SHALL keep `ObjectStoreRetentionWorker` and `PackageRetentionWorker` scheduled independently of boot-time env vars and SHALL evaluate `object_store_retention_enabled`, `object_store_retention_dry_run`, and `dashboard_package_retention_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` at execution time.
Toggle controls SHALL be exposed on `/settings/data-retention` and `PATCH /api/v1/settings/runtime-features/artifact_retention` gated by `settings.data_retention.manage`.

#### Scenario: Pausing object store retention takes effect on the next run
- **GIVEN** `OBJECT_STORE_RETENTION_ENABLED=true` at boot with no DB override
- **WHEN** an operator with `settings.data_retention.manage` sets `object_store_retention_enabled` to `false` on `/settings/data-retention`
- **THEN** the next scheduled `ObjectStoreRetentionWorker` run SHALL skip deletion without restarting `core-elx`

#### Scenario: Enabling dashboard package retention activates cleanup without restart
- **GIVEN** `DASHBOARD_PACKAGE_RETENTION_ENABLED=false` at boot with no DB override
- **WHEN** an operator enables `dashboard_package_retention_enabled`
- **THEN** the next scheduled `PackageRetentionWorker` run SHALL execute retention without restarting `web-ng`

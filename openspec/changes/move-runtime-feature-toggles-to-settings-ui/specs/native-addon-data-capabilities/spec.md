## ADDED Requirements

### Requirement: Native Add-on and First-Party Plugin Auto-Sync Toggles Are DB-Backed
The system SHALL start `NativeAddonSyncScheduler` and `FirstPartySyncScheduler` unconditionally and SHALL check `native_addon_auto_sync` and `first_party_plugin_auto_sync` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` on each tick and version-change enqueue.
Controls SHALL be exposed on `/settings/agents/addons` and `/settings/agents/plugins/updates` and via `PATCH /api/v1/settings/runtime-features/artifact_sync` gated by `settings.plugins.manage`.

#### Scenario: Disabling native add-on auto-sync halts scheduled imports without restart
- **GIVEN** `SERVICERADAR_NATIVE_ADDON_AUTO_SYNC=true` at boot
- **WHEN** an operator with `settings.plugins.manage` sets `native_addon_auto_sync` to `false` on `/settings/agents/addons`
- **THEN** subsequent scheduler ticks and release-version checks SHALL skip automatic native add-on import without restarting `web-ng`

#### Scenario: Re-enabling first-party plugin auto-sync resumes imports without restart
- **GIVEN** `first_party_plugin_auto_sync` was set to `false` in the database
- **WHEN** an operator sets it back to `true` on `/settings/agents/plugins/updates`
- **THEN** the next scheduler tick SHALL resume automatic first-party Wasm plugin imports without restarting `web-ng`

### Requirement: Docker Resource Metrics Toggle Uses the Workload Identity Add-on Contract
The system SHALL expose `collect_docker_metrics` through the Workload Identity native add-on configuration schema (`addons/workload-identity/config.schema.json`), UI form, and HTTP configuration API rather than duplicating it as a global runtime toggle in `RuntimeFeatureSettings`.

#### Scenario: Operator configures Docker resource metrics per add-on profile
- **WHEN** an operator edits a Workload Identity add-on profile or assignment configuration
- **THEN** `collect_docker_metrics` SHALL be editable and validated against `addons/workload-identity/config.schema.json`
- **AND** no separate global `collect_docker_metrics` column SHALL be added to `platform.runtime_feature_settings`

## ADDED Requirements

### Requirement: Identity Promotion and Fingerprinting Toggles Are DB-Backed
The system SHALL read `sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, and `topology_endpoint_identity_promotion_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime`, exposing controls on `/settings/networks/inventory-cleanup` and `PATCH /api/v1/settings/runtime-features/identity_policy` gated by `settings.networks.manage`.
The existing `core.identity.*` Helm keys and `SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION` env var SHALL serve only as initial bootstrap defaults when the corresponding DB override is `NULL`.

#### Scenario: Topology endpoint identity promotion toggles live in mapper ingestion
- **GIVEN** `SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION=false` at boot with no DB override
- **WHEN** an operator with `settings.networks.manage` enables `topology_endpoint_identity_promotion_enabled` on `/settings/networks/inventory-cleanup`
- **THEN** `mapper_results_ingestor` SHALL read the updated value from `RuntimeFeatureSettingsRuntime` on the next batch without restarting `core-elx`

#### Scenario: Identity policy controls are discoverable from Discovery settings
- **WHEN** an operator visits `/settings/networks/discovery`
- **THEN** the page SHALL provide a link to `/settings/networks/inventory-cleanup` for identity promotion and fingerprinting policy toggles

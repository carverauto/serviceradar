## ADDED Requirements

### Requirement: Prefix Tag Enrichment and Geo Tag Derivation Toggles Are DB-Backed
The system SHALL read `prefix_tag_enrichment_enabled` and `geo_tag_derivation_enabled` from `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` rather than static boot-time application config, exposing controls on `/settings/networks/prefix-tags` and `PATCH /api/v1/settings/runtime-features/prefix_tags` gated by `settings.prefix_tags.manage`.

#### Scenario: Enabling prefix tag enrichment applies without restart
- **GIVEN** `SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED=false` at boot with no DB override
- **WHEN** an operator with `settings.prefix_tags.manage` enables `prefix_tag_enrichment_enabled`
- **THEN** ingestion nodes SHALL begin applying prefix-tag enrichment on subsequent flow batches without restarting `core-elx`

#### Scenario: Disabling geo tag derivation stops new derivations immediately
- **WHEN** an operator disables `geo_tag_derivation_enabled` on `/settings/networks/prefix-tags`
- **THEN** subsequent flow enrichment passes SHALL skip geo-tag derivation across all ingestion replicas without restart

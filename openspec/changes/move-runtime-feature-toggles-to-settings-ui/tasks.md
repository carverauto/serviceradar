## 1. Slice 1 - Core Runtime Toggle Store, Cache, API, MCP & Remote Access

- [ ] 1.1 Create `ServiceRadar.Security.RuntimeFeatureSettings` Ash resource in `ServiceRadar.Security` (`platform.runtime_feature_settings`, singleton `key = "default"`, nullable boolean override columns for all toggle groups, `AshPaperTrail.Resource` with `StampAuditActor`, per-group update actions gated by owning RBAC permissions, and `bootstrap_defaults/0`).
- [ ] 1.2 Generate and apply the Ash migration for `platform.runtime_feature_settings` and `platform.runtime_feature_settings_versions` via `mix ash.codegen`, and register `RuntimeFeatureSettings` in `ServiceRadar.Security.AuditHistory` `@default_resources`.
- [ ] 1.3 Implement `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` GenServer owning ETS table `:serviceradar_runtime_feature_settings` (`read_concurrency: true`), subscribing to `ServiceRadar.PubSub` topic `"runtime_feature_settings:changed"` and `:nodeup` reconnects, exposing `enabled?/1`, `value/1`, `snapshot/0`, `describe/1`, `describe_group/1`, and `refresh/0`, and broadcasting post-commit via `NotificationQueue.after_commit/1`.
- [ ] 1.4 Implement availability resolvers separating deployment-level gates (missing sidecar/entitlement, SSH CA signer binary/Secret mount, `GeoLite2-City.mmdb` presence) from operator toggles.
- [ ] 1.5 Add `ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsController` with `GET /api/v1/settings/runtime-features`, `GET /api/v1/settings/runtime-features/:group`, and `PATCH /api/v1/settings/runtime-features/:group` (accepting `true`, `false`, or `null` to reset to bootstrap default), wire routes in `elixir/web-ng/lib/serviceradar_web_ng_web/router.ex`, and cover negative/denial cases in `ServiceRadarWebNGWeb.Auth.NarrowScopes` tests.
- [ ] 1.6 Delegate `ServiceRadarWebNGWeb.FeatureFlags` (`mcp_enabled?/0`, `mcp_client_credentials_enabled?/0`, `remote_access_*_enabled?/0`) and `ServiceRadarWebNG.OAuth.Client.mcp_enabled?/0` to `RuntimeFeatureSettingsRuntime` (removing boot-time env reads on hot paths while keeping env as bootstrap default).
- [ ] 1.7 Remove `feature_flag:` nav gates from `:mcp_sessions`, `:host_keys`, and `:desktop_targets` in `ServiceRadarWebNGWeb.Settings.Catalog`.
- [ ] 1.8 Add live toggle controls, source indicators (`database` vs `bootstrap_default`), reset-to-default actions, availability warnings, and disabled-state banners to `/settings/mcp-sessions`, `/settings/networks/host-keys`, and `/settings/networks/desktop-targets`.
- [ ] 1.9 Add unit, API, RBAC, PubSub invalidation, availability-gate, and LiveView tests for Slice 1 (following `test-audit` and `web-ng` lane tagging rules).

## 2. Slice 2 - Enrichment, GeoLite, Auto-Sync, Retention, Identity Policy & Catalog Refresh

- [ ] 2.1 Wire `prefix_tag_enrichment_enabled` and `geo_tag_derivation_enabled` to `RuntimeFeatureSettingsRuntime` in prefix-tag/flow enrichment paths and add toggle controls on `/settings/networks/prefix-tags`.
- [ ] 2.2 Wire `geolite_city_enabled` to `RuntimeFeatureSettingsRuntime` with live `Geolix.load_database/1` and `Geolix.unload_database/1` reload in `ServiceRadar.Observability.GeoIP` gated by `GeoLite2-City.mmdb` file availability, and add toggle controls on `/settings/flows`.
- [ ] 2.3 Start `NativeAddonSyncScheduler` and `FirstPartySyncScheduler` unconditionally in `elixir/web-ng/lib/serviceradar_web_ng/application.ex`, gate execution and version-change sync on `RuntimeFeatureSettingsRuntime.enabled?/1`, and add toggle controls on `/settings/agents/addons` and `/settings/agents/plugins/updates`.
- [ ] 2.4 Keep `ObjectStoreRetentionWorker` and `PackageRetentionWorker` scheduled independently of boot env vars, read `object_store_retention_enabled`, `object_store_retention_dry_run`, and `dashboard_package_retention_enabled` from `RuntimeFeatureSettingsRuntime` at perform time, and add toggle controls on `/settings/data-retention`.
- [ ] 2.5 Wire `sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, and `topology_endpoint_identity_promotion_enabled` (`mapper_results_ingestor.ex`) to `RuntimeFeatureSettingsRuntime`, add toggle controls on `/settings/networks/inventory-cleanup`, and add a cross-link from `/settings/networks/discovery`.
- [ ] 2.6 Start `BumblebeeCatalogScheduler` unconditionally in `elixir/serviceradar_core/lib/serviceradar/cluster/coordinator_children.ex`, gate `BumblebeeCatalogRefreshWorker.perform/1` on `RuntimeFeatureSettingsRuntime.enabled?(:bumblebee_catalog_refresh_enabled)`, and add toggle controls on `/settings/catalog`.
- [ ] 2.7 Add focused unit, API, live-reload, worker-gating, and LiveView tests for all Slice 2 groups.

## 3. Slice 3 - Workload Resource Metrics Contract Parity & Helm Docs Cleanup

- [ ] 3.1 Verify `collect_docker_metrics` in `addons/workload-identity/config.schema.json` is rendered, validated, and persisted cleanly through the Workload Identity add-on configuration UI and HTTP API (no duplicate global toggle added).
- [ ] 3.2 Add documentation cross-referencing Linux cgroup v2 workload resource metrics on `/settings/sysmon` and Docker `collect_docker_metrics` in the Workload Identity add-on profile.
- [ ] 3.3 Update `helm/serviceradar/values.yaml` comments and operator documentation to note that moved env/Helm keys serve as initial bootstrap defaults when no CNPG override exists, while sidecar/entitlement gates remain deployment-managed.
- [ ] 3.4 Run contract and OpenSpec validation checks across all touched modules and docs.

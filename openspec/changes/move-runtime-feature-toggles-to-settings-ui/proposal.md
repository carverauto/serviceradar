# Change: Move Runtime Feature Toggles to Settings UI

## Why

Today, operators must edit Helm values or container environment variables and restart `web-ng` or `core-elx` pods to toggle runtime capabilities such as the MCP server, Remote Access protocols, prefix-tag and GeoLite City enrichment, artifact auto-sync, object-store and dashboard-package retention, identity promotion policies, and Bumblebee catalog refresh. That makes toggling slow and fragile for self-hosted deployments and prevents tenants on `serviceradar.cloud` from self-serving runtime policy changes without platform intervention.

Moving these toggles into CNPG-backed Settings resources with an authenticated HTTP/JSON API and cluster-wide ETS + PubSub cache invalidation gives `serviceradar.cloud` and self-hosted deployments an identical, zero-restart, audited control plane.

## What Changes

- Add singleton Ash resource `ServiceRadar.Security.RuntimeFeatureSettings` (`platform.runtime_feature_settings`) in `ServiceRadar.Security`, audited via `AshPaperTrail` (`platform.runtime_feature_settings_versions`) and surfaced in `ServiceRadar.Security.AuditHistory` (Settings -> Audit -> History).
- Add ETS + `Phoenix.PubSub` runtime cache `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` subscribing to `"runtime_feature_settings:changed"` on `ServiceRadar.PubSub` with `:nodeup` refresh so every `web-ng` and `core-elx` replica converges immediately with zero pod restart and zero hot-path DB reads.
- Establish a clear precedence and availability model:
  - Explicit CNPG override (`true` or `false`) is authoritative at runtime.
  - Existing Helm values and environment variables serve only as initial bootstrap defaults when a DB override is `NULL` (or no row exists yet).
  - Infrastructure/entitlement availability gates (optional/paid sidecars such as `trivy`, `falco`, `vantage`, `nvr`, SSH CA signer Secret mounts, TURN shared secrets, and GeoLite MMDB file presence) remain cleanly separated from operator toggles so an operator toggle cannot force-enable an unprovisioned dependency.
- Expose authenticated, RBAC-protected HTTP/JSON endpoints (`GET /api/v1/settings/runtime-features`, `GET /api/v1/settings/runtime-features/:group`, `PATCH /api/v1/settings/runtime-features/:group`) via `ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsController`, explicitly denied to narrow-scoped mobile/CLI tokens via `ServiceRadarWebNGWeb.Auth.NarrowScopes`.
- Remove boot-time `feature_flag` navigation gates from `ServiceRadarWebNGWeb.Settings.Catalog` for toggleable Settings pages (`:mcp_sessions`, `:host_keys`, `:desktop_targets`). Settings pages always render in navigation for permitted users with an explicit Enabled/Disabled toggle and status banner.
- Move nine toggle groups onto their existing Settings pages across three phased slices:
  1. **MCP Server** -> `/settings/mcp-sessions` (`mcp_enabled`, `mcp_client_credentials_enabled`)
  2. **Remote Access** -> `/settings/networks/host-keys` & `/settings/networks/desktop-targets` (`remote_access_ssh_enabled`, `remote_access_desktop_rdp_enabled`, `remote_access_app_enabled`, `remote_access_tcp_enabled`, `remote_access_browser_key_remember_enabled`, `remote_access_ssh_ca_signer_enabled`, `remote_access_ssh_host_key_skip_verify_enabled`, `remote_access_target_host_override_enabled`, `remote_access_target_port_override_enabled`)
  3. **Prefix Tag Enrichment & Geo Tag Derivation** -> `/settings/networks/prefix-tags` (`prefix_tag_enrichment_enabled`, `geo_tag_derivation_enabled`)
  4. **GeoLite City Enrichment** -> `/settings/flows` (`geolite_city_enabled`, with live `Geolix` load/unload)
  5. **Native Add-on & First-Party Plugin Auto-Sync** -> `/settings/agents/addons` & `/settings/agents/plugins/updates` (`native_addon_auto_sync`, `first_party_plugin_auto_sync`)
  6. **Object Store & Dashboard Package Retention** -> `/settings/data-retention` (`object_store_retention_enabled`, `object_store_retention_dry_run`, `dashboard_package_retention_enabled`)
  7. **Identity Auto-Promotion & Fingerprinting** -> `/settings/networks/inventory-cleanup` (`sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, `topology_endpoint_identity_promotion_enabled`)
  8. **Bumblebee Catalog Refresh** -> `/settings/catalog` (`bumblebee_catalog_refresh_enabled`)
  9. **Workload Resource Metrics** -> Linux cgroup v2 tracked in flight on `/settings/sysmon`; Docker `collect_docker_metrics` surfaced explicitly on the Workload Identity add-on configuration contract (`addons/workload-identity/config.schema.json`) rather than duplicated as a global toggle.
- **Note on compatibility**: Existing Helm values and env vars are NOT removed in this change; they remain supported as bootstrap defaults when DB overrides are `NULL`. No breaking change to existing deployments on upgrade.

## Impact

- Affected specs:
  - `runtime-feature-toggles` (new capability)
  - `mcp`
  - `prefix-tagging`
  - `observability-netflow`
  - `warehouse-retention`
  - `native-addon-data-capabilities`
  - `solution-packs-catalog`
  - `device-identity-reconciliation`
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/security.ex`
  - `elixir/serviceradar_core/lib/serviceradar/security/runtime_feature_settings.ex` (new)
  - `elixir/serviceradar_core/lib/serviceradar/security/runtime_feature_settings_runtime.ex` (new)
  - `elixir/serviceradar_core/lib/serviceradar/security/audit_history.ex`
  - `elixir/serviceradar_core/lib/serviceradar/boot_config/` (bootstrap defaults only)
  - `elixir/serviceradar_core/lib/serviceradar/observability/geoip.ex`
  - `elixir/serviceradar_core/lib/serviceradar/object_store/retention_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/cluster/coordinator_children.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/core_crontab.ex`
  - `elixir/serviceradar_core/lib/serviceradar/network_discovery/mapper_results_ingestor.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/feature_flags.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/settings/catalog.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/runtime_feature_settings_controller.ex` (new)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/auth/narrow_scopes.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/router.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng/oauth/client.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng/application.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng/plugins/first_party_sync_worker.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng/plugins/native_addon_sync_worker.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng/dashboards/package_retention_worker.ex`
  - Target Settings LiveViews under `elixir/web-ng/lib/serviceradar_web_ng_web/live/`
  - `addons/workload-identity/config.schema.json` (contract parity verification)
  - `helm/serviceradar/values.yaml` (comments clarifying bootstrap-default semantics)

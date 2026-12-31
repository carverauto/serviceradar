## Context

ServiceRadar runs in two operating modes that share the same codebase:

- **Self-hosted**: operators deploy via Helm (`helm/serviceradar/values.yaml`) or Docker Compose.
- **Managed (`serviceradar.cloud`)**: tenants share the same control-plane image and cannot edit Helm values or restart pods to flip runtime capabilities.

Today, several runtime switches live only in `elixir/serviceradar_core/lib/serviceradar/boot_config/**`, `elixir/web-ng/config/runtime.exs`, `elixir/web-ng/lib/serviceradar_web_ng_web/feature_flags.ex`, `elixir/serviceradar_core/lib/serviceradar/cluster/coordinator_children.ex`, and `elixir/serviceradar_core/lib/serviceradar/jobs/core_crontab.ex`. Furthermore, `ServiceRadarWebNGWeb.Settings.Catalog` hides three Settings views behind boot-time `feature_flag:` gates (`:mcp`, `:remote_access_ssh`, `:remote_access_desktop_rdp`), making those features invisible when disabled and impossible to turn on from the UI.

Existing settings patterns in the repository already establish the idioms we follow:

- Singleton Ash resources in `platform` keyed by `key = "default"` (for example `DeviceCleanupSettings`, `BmpSettings`, `MtrSettings`, `AuthorizationSettings`).
- `AshPaperTrail.Resource` with `ServiceRadar.Security.Changes.StampAuditActor`, aggregated by `ServiceRadar.Security.AuditHistory`.
- Post-commit `Phoenix.PubSub.broadcast/3` on `ServiceRadar.PubSub` via `NotificationQueue.after_commit/1` (as in `ServiceRadar.Identity.AuthSettings`).
- ETS cache with `:nodeup` / PubSub invalidation (as in `ServiceRadar.AgentConfig.ConfigCache` and `ServiceRadar.PrefixTags.Loader`).
- API-first domain boundaries with `RBAC.Catalog` permission checks and `ServiceRadarWebNGWeb.Auth.NarrowScopes`.

## Goals / Non-Goals

### Goals
- Move runtime operator toggles from Helm/env-only configuration into CNPG-backed settings with zero-restart propagation across all `web-ng` and `core-elx` replicas.
- Preserve existing Helm/env behavior on upgrade by treating env values as initial bootstrap defaults when no explicit DB override is set.
- Keep infrastructure/entitlement availability gates cleanly separated from operator toggles.
- Deliver every toggle group API-first: shared Ash resource/domain service, authenticated RBAC-protected `GET`/`PATCH` HTTP/JSON API, `AshPaperTrail` audit trail, and Settings UI page.
- Remove boot-time `feature_flag` navigation gates from toggleable Settings pages so operators can always discover, inspect, and toggle them.
- Align Docker `collect_docker_metrics` explicitly with the existing Workload Identity add-on configuration contract rather than duplicating it as a global toggle.

### Non-Goals
- Removing or renaming existing Helm values or environment variables in this change.
- Moving deployment-level sidecar provisioning, entitlement gates, or secrets (`trivy`, `falco`, `vantage`, `nvr`, SSH CA private key mounts, TURN shared secrets, cosign public keys, egress proxies) into CNPG operator toggles.
- Re-implementing Linux cgroup v2 workload resource metrics on `/settings/sysmon` (already in flight separately).
- Introducing a per-user feature-flagging or A/B experimentation engine; these are deployment-scoped operational toggles.
- Changing credential storage rules (credentials remain in `platform.network_credential_secrets`).

## Decisions

### 1. Storage Schema & Module Names

We place the singleton runtime toggle resource in `ServiceRadar.Security` because that domain already enables `AshPaperTrail.Domain` and hosts deployment-level security/audit configuration:

- **Ash Resource**: `ServiceRadar.Security.RuntimeFeatureSettings`
  - Domain: `ServiceRadar.Security`
  - Table: `platform.runtime_feature_settings` (singleton row with primary key `key = "default"`)
  - Extension: `AshPaperTrail.Resource` with version table `platform.runtime_feature_settings_versions`, using `ServiceRadar.Security.Changes.StampAuditActor`, and added to `@default_resources` in `ServiceRadar.Security.AuditHistory`.
  - Authorization: `Ash.Policy.Authorizer` with `system_bypass()`, per-group read/write actions gated by the owning RBAC permission from `ServiceRadar.Identity.RBAC.Catalog` (see Section 5).
  - Notifier / post-commit broadcast: `NotificationQueue.after_commit/1` broadcasts `{:runtime_feature_settings_updated, %{group: group, revision: record.revision, updated_at: record.updated_at}}` on `ServiceRadar.PubSub` topic `"runtime_feature_settings:changed"`.
- **Runtime Cache & PubSub Owner**: `ServiceRadar.Security.RuntimeFeatureSettingsRuntime`
  - GenServer started in `serviceradar_core` supervision tree (available to both `core-elx` and `web-ng`).
  - Owns public ETS table `:serviceradar_runtime_feature_settings` (`:named_table, :set, :public, read_concurrency: true`).
  - Loads singleton row from CNPG at startup, subscribes to `"runtime_feature_settings:changed"` on `ServiceRadar.PubSub`, and subscribes to `:net_kernel.monitor_nodes/1` to refresh after `:nodeup` reconnects (preventing missed broadcasts during partitions).
  - Provides pure, non-blocking ETS reads: `enabled?(key)`, `value(key)`, `snapshot()`, `describe(key)`, `describe_group(group)`.
  - Uses ETS rather than `:persistent_term` to avoid global GC pauses when operators toggle settings and to eliminate TTL-only staleness windows when disabling security-sensitive endpoints such as `/mcp` or Remote Access.
  - Exposes `refresh/0` for explicit synchronous reloads in tests and after local writes.
- **API Controller**: `ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsController`
  - `GET /api/v1/settings/runtime-features` (returns only groups permitted for `current_scope`)
  - `GET /api/v1/settings/runtime-features/:group`
  - `PATCH /api/v1/settings/runtime-features/:group`
  - Registered as **denied** (not allow-listed) for narrow-scoped mobile/CLI tokens in `ServiceRadarWebNGWeb.Auth.NarrowScopes` policy coverage tests.
- **Bootstrap Defaults Helper**: `ServiceRadar.Security.RuntimeFeatureSettings.bootstrap_defaults/0`
  - Computes a pure map from the existing `Application.get_env` keys populated by `ServiceRadar.BootConfig.*` and `elixir/web-ng/config/runtime.exs`.
  - Never requires a restart to override; only consulted when the corresponding DB column is `NULL` or no singleton row exists yet.

### 2. Nullable Override Columns & Precedence Model

Every boolean toggle attribute on `platform.runtime_feature_settings` is a **nullable boolean** (`:boolean, allow_nil?: true, default: nil`):

1. **DB override (`true` | `false`)**: authoritative across all replicas once committed.
2. **Bootstrap default (`NULL` in DB or missing row)**: falls back to the Helm/env value loaded at boot by `BootConfig` / `runtime.exs`, or the compiled-in product default if unset.
3. **Reset to deployment default**: `PATCH`ing a field to `null` clears the DB override back to `NULL` so the deployment inherits its Helm/env bootstrap default again.

Rationale: Nullable columns make upgrades zero-risk (existing Helm deployments keep their exact effective state before anyone visits Settings UI) while giving operators explicit visibility into whether a value came from `"database"` or `"bootstrap_default"`.

Each API response item carries:

```json
{
  "key": "mcp_enabled",
  "group": "mcp",
  "effective_enabled": true,
  "db_override": true,
  "bootstrap_default": false,
  "source": "database",
  "availability": {
    "available": true,
    "reason": null
  },
  "requires_permission": "settings.mcp.manage"
}
```

### 3. Separation of Operator Toggles vs. Infrastructure/Entitlement Availability Gates

Two distinct concepts MUST NOT be conflated:

- **Operator toggle** (DB-backed, changeable in Settings UI / HTTP API with zero restart): "Should this capability run?"
- **Infrastructure/entitlement availability gate** (deployment-supplied, read-only in Settings UI): "Does this deployment have the sidecar, license entitlement, Secret mount, or local asset required to run it?"

Examples of availability gates kept out of operator toggles:
- Optional/paid sidecars: `trivy`, `falco`, `vantage`, `nvr`.
- Secret mounts & binaries: `remoteAccess.sshCaSigner` private key mount & command, `remoteAccess.sshCertificatePolicy` Secret, `remoteAccess.desktop.rdp.webRTC.turn` shared secret, first-party plugin Cosign public key & registry pull credentials.
- On-disk runtime assets: `GeoLite2-City.mmdb` file presence for `geolite_city_enabled`.

Effective runtime state is `availability.available? and (db_override ?? bootstrap_default)`. When `availability.available?` is `false`, the Settings UI displays the toggle as unavailable with the concrete `availability.reason` (and prevents misleading "Enabled" claims), while preserving the operator's stored preference.

### 4. Always-Visible Settings Navigation

In `ServiceRadarWebNGWeb.Settings.Catalog`, remove the three boot-time `feature_flag:` gates:
- `:mcp_sessions` (`/settings/mcp-sessions`): remove `feature_flag: :mcp`.
- `:host_keys` (`/settings/networks/host-keys`): remove `feature_flag: :remote_access_ssh`.
- `:desktop_targets` (`/settings/networks/desktop-targets`): remove `feature_flag: :remote_access_desktop_rdp`.

Leave `capability:` gates (such as `:collectors_enabled` on `/admin/collectors`) untouched because those represent deployment-level entitlement/infrastructure availability, not operator runtime toggles.

Each un-gated Settings page renders an explicit Enabled/Disabled toggle control and status banner when its capability is disabled (rather than hiding the page or returning 404). The underlying runtime protocol/endpoint (for example `/mcp`, `/.well-known/oauth-*`, Remote Access target intents) continues to fail closed (404 / disabled error) when disabled.

Note on pending OpenSpec conflict check: `openspec/changes/redesign-settings-catalog-nav/specs/settings-navigation/spec.md` is a pending change (not yet in `openspec/specs/`). That draft describes hiding views whose `feature_flag` is disabled. During implementation, any view whose switch moves to DB-backed runtime settings sets `feature_flag: nil` in `Settings.Catalog`, so it stays consistent without breaking the `feature_flag` mechanism for genuinely non-toggleable views (such as `:god_view` if kept gated).

### 5. Concrete Toggle Group Mapping

| Group (`:group`) | Columns on `RuntimeFeatureSettings` | Existing Bootstrap Env / Helm Key | Settings Page | Ash Update Action | Owning RBAC Permission |
| --- | --- | --- | --- | --- | --- |
| `mcp` | `mcp_enabled`, `mcp_client_credentials_enabled` | `SERVICERADAR_MCP_ENABLED` / `webNg.mcpEnabled`, `SERVICERADAR_MCP_CLIENT_CREDENTIALS_ENABLED` / `webNg.mcpClientCredentialsEnabled` | `/settings/mcp-sessions` | `:update_mcp` | `settings.mcp.manage` |
| `remote_access` | `remote_access_ssh_enabled`, `remote_access_desktop_rdp_enabled`, `remote_access_app_enabled`, `remote_access_tcp_enabled`, `remote_access_browser_key_remember_enabled`, `remote_access_ssh_ca_signer_enabled`, `remote_access_ssh_host_key_skip_verify_enabled`, `remote_access_target_host_override_enabled`, `remote_access_target_port_override_enabled` | `SERVICERADAR_REMOTE_ACCESS_*` / `remoteAccess.*` | `/settings/networks/host-keys` (SSH, CA signer, host-key & override policies) & `/settings/networks/desktop-targets` (RDP, app, TCP protocol toggles) | `:update_remote_access` | `settings.remote_access_host_keys.manage` (SSH host-key/CA/remember policies) or `settings.edge.manage` (desktop/app/TCP toggles) |
| `prefix_tags` | `prefix_tag_enrichment_enabled`, `geo_tag_derivation_enabled` | `SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED`, `SERVICERADAR_GEO_TAG_DERIVATION_ENABLED` | `/settings/networks/prefix-tags` | `:update_prefix_tags` | `settings.prefix_tags.manage` |
| `geoip` | `geolite_city_enabled` | `GEOLITE_CITY_ENABLED` | `/settings/flows` | `:update_geoip` | `settings.netflow.manage` |
| `artifact_sync` | `native_addon_auto_sync`, `first_party_plugin_auto_sync` | `SERVICERADAR_NATIVE_ADDON_AUTO_SYNC` / `webNg.nativeAddonImport.autoSyncEnabled`, `SERVICERADAR_FIRST_PARTY_PLUGIN_AUTO_SYNC` / `webNg.firstPartyPluginImport.autoSyncEnabled` | `/settings/agents/addons` & `/settings/agents/plugins/updates` | `:update_artifact_sync` | `settings.plugins.manage` |
| `artifact_retention` | `object_store_retention_enabled`, `object_store_retention_dry_run`, `dashboard_package_retention_enabled` | `OBJECT_STORE_RETENTION_ENABLED`, `OBJECT_STORE_RETENTION_DRY_RUN` / `objectStoreRetention.*`, `DASHBOARD_PACKAGE_RETENTION_ENABLED` | `/settings/data-retention` | `:update_artifact_retention` | `settings.data_retention.manage` |
| `identity_policy` | `sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, `topology_endpoint_identity_promotion_enabled` | `core.identity.sightingsOnlyMode`, `core.identity.promotion.enabled`, `core.identity.fingerprinting.enabled`, `SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION` | `/settings/networks/inventory-cleanup` | `:update_identity_policy` | `settings.networks.manage` |
| `catalog_refresh` | `bumblebee_catalog_refresh_enabled` | `BUMBLEBEE_CATALOG_REFRESH_ENABLED` / `bumblebeeCatalogRefresh.enabled` | `/settings/catalog` | `:update_catalog_refresh` | `catalog.repositories.manage` |

Notes on specific groups verified against current repository code:

- **Identity policy (`/settings/networks/inventory-cleanup` vs `/settings/networks/discovery`)**: `/settings/networks/discovery` (`NetworksLive.Index`) owns Sweep Groups, Scanner Profiles, and Active Scans. `/settings/networks/inventory-cleanup` (`InventoryCleanupLive`) already owns device lifecycle policy (ephemeral expiry, source retirement, purge retention). Putting `sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, and `topology_endpoint_identity_promotion_enabled` on `/settings/networks/inventory-cleanup` keeps identity lifecycle controls together; `/settings/networks/discovery` links to it for topology endpoint promotion. Notably, `core.identity.sightingsOnlyMode`, `core.identity.promotion.enabled`, and `core.identity.fingerprinting.enabled` exist in `helm/serviceradar/values.yaml` today without template wiring into `core-elx` (only `SightingsOnly` exists on `go/pkg/models/config.go:152`), whereas `SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION` is actively read in `mapper_results_ingestor.ex:1399`. Moving these into `RuntimeFeatureSettings` eliminates the dead-Helm-key drift.
- **GeoLite City live reload**: `ServiceRadar.Observability.GeoIP` currently builds `:geolite_databases` at boot in `boot_config/core/addons.ex` and `boot_config/release/topology.ex`. When `geolite_city_enabled` changes, a PubSub subscriber in `GeoIP` (or reload hook triggered by `RuntimeFeatureSettingsRuntime`) calls `Geolix.load_database/1` or `Geolix.unload_database/1` for `:geolite2_city` when `GeoLite2-City.mmdb` is present on disk, with no pod restart.
- **Unconditionally started schedulers/workers**:
  - `FirstPartySyncScheduler` and `NativeAddonSyncScheduler` in `web-ng/application.ex` start unconditionally and check `RuntimeFeatureSettingsRuntime.enabled?/1` inside their workers on each tick (and before version-change enqueue).
  - `ObjectStoreRetentionWorker` (`core_crontab.ex`) and `PackageRetentionWorker` stay scheduled and check `RuntimeFeatureSettingsRuntime.enabled?/1` (and `object_store_retention_dry_run`) at perform time.
  - `BumblebeeCatalogScheduler` in `coordinator_children.ex` starts unconditionally on the coordinator and `BumblebeeCatalogRefreshWorker.perform/1` checks `RuntimeFeatureSettingsRuntime.enabled?(:bumblebee_catalog_refresh_enabled)`.
- **Remote Access CA signer**: `remote_access_ssh_ca_signer_enabled` toggles signer usage at runtime only when the infrastructure availability gate confirms the signer binary and Secret mount (`SERVICERADAR_REMOTE_ACCESS_SSH_CA_SIGNER_COMMAND` / mounted CA key file) are present.
- **Workload Resource Metrics (Slice 3)**: Linux cgroup v2 collection is already in flight on `/settings/sysmon` and is not duplicated here. Docker container resource metrics (`collect_docker_metrics`) **already exist** in `addons/workload-identity/config.schema.json`. Slice 3 ensures the Workload Identity add-on configuration UI/API contract surfaces `collect_docker_metrics` cleanly with documentation parity rather than adding a duplicate global toggle in `RuntimeFeatureSettings`.

### 6. Phased Rollout Slices

1. **Slice 1 (Core foundation + MCP + Remote Access)**:
   - Migration + `ServiceRadar.Security.RuntimeFeatureSettings` + `AshPaperTrail` registration in `AuditHistory`.
   - `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` (ETS + `Phoenix.PubSub` + `:nodeup` refresh + bootstrap fallback).
   - `ServiceRadarWebNGWeb.Api.RuntimeFeatureSettingsController` + router + `NarrowScopes` tests.
   - `FeatureFlags` and `OAuth.Client.mcp_enabled?/0` delegation.
   - Remove `feature_flag:` gates from `:mcp_sessions`, `:host_keys`, and `:desktop_targets` in `Settings.Catalog`.
   - UI toggles & status banners on `/settings/mcp-sessions`, `/settings/networks/host-keys`, and `/settings/networks/desktop-targets`.
2. **Slice 2 (Enrichment, GeoLite, Auto-Sync, Retention, Identity Policy, Catalog Refresh)**:
   - Wire `prefix_tag_enrichment_enabled` and `geo_tag_derivation_enabled` into `PrefixTags`/flow enrichment runtime reads and `/settings/networks/prefix-tags`.
   - Wire `geolite_city_enabled` into `GeoIP` live `Geolix` load/unload and `/settings/flows`.
   - Wire `native_addon_auto_sync` and `first_party_plugin_auto_sync` into unconditional schedulers/workers and `/settings/agents/addons` + `/settings/agents/plugins/updates`.
   - Wire `object_store_retention_enabled`, `object_store_retention_dry_run`, and `dashboard_package_retention_enabled` into workers and `/settings/data-retention`.
   - Wire `sightings_only_mode`, `identity_promotion_enabled`, `identity_fingerprinting_enabled`, and `topology_endpoint_identity_promotion_enabled` into `mapper_results_ingestor.ex` / identity pipeline and `/settings/networks/inventory-cleanup`.
   - Wire `bumblebee_catalog_refresh_enabled` into `coordinator_children.ex` / `BumblebeeCatalogRefreshWorker` and `/settings/catalog`.
3. **Slice 3 (Workload Identity Docker metrics contract parity + Helm docs cleanup)**:
   - Verify and surface `collect_docker_metrics` in the Workload Identity add-on configuration UI/API contract (and link from `/settings/sysmon` documentation note).
   - Update comments in `helm/serviceradar/values.yaml` and operator docs to clarify that env/Helm values act as initial bootstrap defaults when no DB override is stored.

## Risks / Trade-offs

- **Security toggle flip latency across replicas** -> Mitigated by ETS + `Phoenix.PubSub` invalidation after commit plus `:nodeup` refresh, converging within milliseconds without `:persistent_term` GC pauses. If PubSub is temporarily unavailable, the periodic `:nodeup` / manual `refresh/0` recovers consistency, and DB remains the source of truth.
- **Unprovisioned sidecar / missing Secret / missing MMDB file** -> Mitigated by separating read-only `availability` checks from operator toggles so enabling `remote_access_ssh_ca_signer_enabled` without a mounted CA key or `geolite_city_enabled` without `GeoLite2-City.mmdb` surfaces a clear unavailable reason rather than crashing or silently lying.
- **Broad permissions accidentally granting unrelated toggles** -> Mitigated by per-group Ash update actions (`:update_mcp`, `:update_prefix_tags`, etc.) each checked against its owning RBAC permission key in `RBAC.Catalog`.
- **Accidental upgrade regression** -> Mitigated by nullable DB override columns (`NULL` inherits existing Helm/env bootstrap default).

## Migration Plan

1. Ship Slice 1 with Ash-generated migration creating `platform.runtime_feature_settings` and `platform.runtime_feature_settings_versions` with all toggle override columns nullable (`NULL`).
2. Existing deployments continue running with identical effective values from their Helm/env bootstrap defaults.
3. Operators opt into DB overrides per toggle via Settings UI or `PATCH /api/v1/settings/runtime-features/:group`; rollback of any toggle is either flipping it back or `PATCH`ing `null` to restore bootstrap inheritance.
4. Ship Slice 2 and Slice 3 independently behind the same resource and API surface.
5. Do not remove legacy Helm/env vars until a future deprecation release after documentation migration completes.

## Open Questions

- Should `first_party_plugin_auto_approve_within_grant` and `native_addon_auto_approve_addon_ids` also move into `RuntimeFeatureSettings` (or remain a separate approval-policy change)? Left out of this proposal's core toggle set to avoid conflating release auto-import with security auto-approval policy.
- Should `prefix_tag_provider_trie_enabled`, `threat_intel_engine_match_enabled`, and `prefix_tags_loader_enabled` move alongside `prefix_tag_enrichment_enabled` in a follow-on minor column addition once Slice 2 ships?

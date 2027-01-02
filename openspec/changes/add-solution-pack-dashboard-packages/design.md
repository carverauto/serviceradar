## Context
ServiceRadar ships two complementary dashboard models:
1. Portable authored JSON grid dashboards (`AuthoredDashboard`, `dashboards/*.json` in `pack_format_version: 1`).
2. Custom browser-module / Wasm dashboards built with `@carverauto/serviceradar-dashboard-sdk` (`DashboardPackage` + `DashboardInstance`), whose renderer artifact (`renderer.js` or `.wasm`) is stored in NATS JetStream Object Store and served same-origin only after an administrator explicitly enables the package (`status: :enabled`, `verification_status: "verified"`).

Solution Packs already enforce a hard capability boundary for Wasm agent plugins (`plugin_dependencies` in `PackManifest` and `DependencyChecker`): pack installation never auto-approves executable code. SDK browser-module dashboards share the exact same trust boundary because `dashboard-browser-module-v1` executes trusted JavaScript in the operator's browser.

## Goals / Non-Goals
- Goals:
  - Backward-compatible extension to `pack_format_version: 1` supporting both external (`dashboard_package_dependencies`) and self-contained bundled (`resources.dashboard_packages`) SDK dashboard packages.
  - Strict separation between cryptographic digest verification (`verification_status: "verified"`, `status: :staged`) and administrator trust/capability approval (`status: :enabled` via `dashboards.packages.enable` at `/settings/dashboards/packages` or `POST /api/v1/dashboard-packages/:id/enable`).
  - API-first staging workflow outside database transactions (since NATS Object Store `put_blob` is external I/O) with OCSF audit logging.
  - Managed `DashboardInstance` reconciliation with drift/detach awareness and no new database migrations.
  - Parity across Elixir validation/reconciliation and `@carverauto/serviceradar-cli` (`pack validate|build|sign|verify|index`).
- Non-Goals:
  - Auto-approving or auto-enabling `:staged` browser-module or Wasm dashboard packages during Solution Pack installation.
  - Bundling `.wasm` agent plugin binaries inside `.srpack` archives (Wasm plugins remain governed by `plugin_dependencies` and `/settings/agents/plugins`).
  - Adding new database columns to `platform.dashboard_instances` (provenance is stored in the existing `metadata["solution_pack"]` JSONB map and `InstalledSolutionPack.resource_manifest["dashboard_packages"]`).

## Decisions
- Decision 1: Keep `pack_format_version: 1` with additive optional fields (`dashboard_package_dependencies` and `resources.dashboard_packages`).
  - Existing packs omit both fields and continue validating identically.
  - `dashboard_package_dependencies` entries specify `dashboard_id` (reverse-DNS), `version_constraint` (SemVer requirement), optional `required` (boolean, default `true`), and optional instance placement (`route_slug`, `placement`, `name`, `settings`).
  - `resources.dashboard_packages` entries specify `dashboard_id`, `version` (exact SemVer matching the bundled manifest), `manifest_file` (`dashboard_packages/<slug>/manifest.json`), `renderer_file` (`dashboard_packages/<slug>/<artifact>`), optional `required` (boolean, default `true`), and optional instance placement (`route_slug`, `placement`, `name`, `settings`). Each bundled entry implicitly participates in dependency readiness with constraint `== <version>` so active install blocks until an admin enables it.
- Decision 2: Cryptographic verification vs. admin approval boundary.
  - Staging a bundled dashboard package validates `manifest_file` with `ServiceRadar.Dashboards.Manifest.from_json/1` and verifies `renderer_file` bytes against both `manifest.files` and `renderer.sha256`.
  - Staging publishes the package via `ServiceRadarWebNG.Dashboards.Packages.publish/3` with `enable_route: false`, `source_type: :upload`, and `source_metadata` tagged with `%{"solution_pack" => %{"pack_id" => ..., "pack_version" => ...}}`. This persists `verification_status: "verified"` (digest checked) while keeping `status: :staged`.
  - `DependencyChecker` treats a dashboard package as `:satisfied` ONLY when `status == :enabled` and `verification_status == "verified"`. A `:staged` package reports `:staged_approval_required` with `review_path: "/settings/dashboards/packages"`.
  - Once an admin clicks Enable in `/settings/dashboards/packages` (or calls `POST /api/v1/dashboard-packages/:id/enable`), the package transitions `:staged -> :enabled` and the pack is ready to install/reconcile.
- Decision 3: Keep JetStream Object Store staging out of `serviceradar_core` and out of DB transactions.
  - `ServiceRadar.Catalog.Reconciler` lives in `serviceradar_core` and wraps CNPG writes in `Ash.transact/2`.
  - `ServiceRadarWebNG.Dashboards.Packages` and `ServiceRadarWebNG.Plugins.Storage` live in `web-ng`.
  - Staging runs in `ServiceRadarWebNG.Catalog.stage_dashboard_packages/3` (exposed via `POST /api/v2/catalog/packs/:slug/stage-dashboard-packages` and invoked by Guided Install Step 2), strictly outside any DB transaction.
- Decision 4: Managed `DashboardInstance` provenance without schema migration.
  - `Reconciler` adds `DashboardInstance` to `@transaction_resources` and reconciles any declared `route_slug` bound to the matched enabled `DashboardPackage.id`.
  - Provenance is stored in `DashboardInstance.metadata["solution_pack"]`: `pack_id`, `pack_version`, `managed`, `template_fingerprint`, `parameter_overrides`, `dashboard_id`.
  - On upgrade, unmodified managed instances update their `dashboard_package_id`, `name`, `placement`, `settings`, and `pack_version` while preserving `owner_id`, `visibility`, and `is_default`. Structurally diverged or detached (`managed: false`) instances are protected unless `decisions["dashboard_package:<route_slug>"] == :reset_to_upstream`.
  - If an existing `DashboardInstance` at `route_slug` belongs to a different `dashboard_id` and is not managed by the same pack, reconciliation fails closed with a conflict error rather than hijacking an unrelated route.
- Decision 5: `SecretFreeValidator` handling of bundled renderer artifacts.
  - `manifest.json` inside `dashboard_packages/<slug>/` is JSON-scanned by `SecretFreeValidator` like every other JSON file.
  - Digest-verified `renderer_file` paths declared in `resources.dashboard_packages` (`.js` / `.mjs` / `.wasm`) are excluded from raw-string heuristic secret scanning (which false-positives on minified JS / binary data), while still subject to `PackArchive` size limits, path traversal rules, and exact SHA-256 verification against `manifest.files` and `renderer.sha256`.

## Risks / Trade-offs
- Bundled JS renderers increase `.srpack` archive size -> Mitigated by existing `PackArchive` hard caps (25 MB compressed, 64 MB uncompressed, 256 entries) and optional external `dashboard_package_dependencies` for large renderers.
- Unapproved packages could look "stuck" during Guided Install -> Mitigated by staging directly in Step 2 with clear status badges (`Staged - Admin Approval Required`), a direct link to `/settings/dashboards/packages`, and a Recheck Dependencies action.
- Route slug collision with an existing manual dashboard -> Mitigated by fail-closed route ownership checks in `Reconciler` (matching `ServiceRadarWebNG.Dashboards.Packages.check_slug_ownership/3`).

## Migration Plan
No database migration required. All changes are additive and backward-compatible with existing `pack_format_version: 1` Solution Packs, catalog indexes, and `DashboardInstance` rows.

# Change: Support SDK Dashboard Packages in Solution Packs

## Why
Solution Packs (`pack_format_version: 1`) currently bundle declarative checks, alert/event/zen rules, and portable JSON grid dashboards (`dashboards/*.json`), and verify Wasm `plugin_dependencies`, but have no way to declare dependencies on, stage, or bind custom browser-module dashboards built with `@carverauto/serviceradar-dashboard-sdk` (`dashboard-browser-module-v1` / `DashboardPackage`). As new integrations ship with rich custom React/map dashboards alongside Wasm plugins and alert rules (such as Asterisk PBX monitoring and upcoming GPS/geofence integrations), operators need a unified Solution Pack workflow that keeps executable browser renderers behind the same explicit admin approval boundary as Wasm plugins.

## What Changes
- Extend `pack_format_version: 1` (backward-compatible) with optional `dashboard_package_dependencies` in `manifest.json` (mirroring `plugin_dependencies`) and optional bundled `resources.dashboard_packages` entries referencing `dashboard_packages/<slug>/manifest.json` and renderer artifacts (`renderer.js` / `.wasm`).
- Extend `ServiceRadar.Catalog.PackManifest` and `SecretFreeValidator` to validate bundled dashboard package manifests via `ServiceRadar.Dashboards.Manifest.from_json/1`, verify renderer SHA-256 digests against both `renderer.sha256` and `manifest.files`, and avoid false-positive raw-string secret heuristics on digest-verified renderer bundles while continuing to enforce strict secret-free scanning on `manifest.json` and all declarative pack files.
- Extend `ServiceRadar.Catalog.DependencyChecker` and `Reconciler` to evaluate `dashboard_package_dependencies` (including implicit dependencies from bundled `resources.dashboard_packages`) against `ServiceRadar.Dashboards.DashboardPackage` (`status == :enabled` and `verification_status == "verified"`), never auto-enabling `:staged` browser-module packages, and reconciling managed `DashboardInstance` placements (`route_slug`, `placement`, `name`, `settings`) with pack provenance in `DashboardInstance.metadata["solution_pack"]` once approved.
- Add an API-first staging service (`ServiceRadarWebNG.Catalog.stage_dashboard_packages/3`) and authenticated RBAC-protected endpoint (`POST /api/v2/catalog/packs/:slug/stage-dashboard-packages`, requiring `catalog.packs.install` and `dashboards.packages.publish`) plus Guided Install Wizard Step 2/3 UI to stage bundled dashboard packages (`status: :staged`, `verification_status: "verified"`, `enable_route: false`) into NATS JetStream Object Store outside DB transactions, surface `/settings/dashboards/packages` for admin approval (`dashboards.packages.enable`), and preview managed dashboard package routes.
- Update `@carverauto/serviceradar-cli` (`serviceradar pack validate|build|sign|verify|index`) to validate `dashboard_package_dependencies` and bundled `dashboard_packages/<slug>/` trees, verify renderer digests, and emit `resource_counts.dashboard_packages` in catalog indexes.
- Update Solution Packs documentation (`docs/docs/solution-packs.md`).

## Impact
- Affected specs: `solution-packs-catalog`
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/catalog/{pack_manifest,secret_free_validator,dependency_checker,reconciler,pack_exporter}.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng/catalog.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/router.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/solution_pack_controller.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/catalog_live/{index,install_wizard_components}.ex`
  - `js/cli/src/pack/{validate,build,index_cmd}.ts` and `js/cli/tests/pack.test.mjs`
  - `docs/docs/solution-packs.md`

## 1. Core Elixir Solution Pack Support (`serviceradar_core`)
- [x] 1.1 Extend `ServiceRadar.Catalog.PackManifest` to validate optional `dashboard_package_dependencies` and `resources.dashboard_packages` (verifying `dashboard_packages/<slug>/manifest.json` via `ServiceRadar.Dashboards.Manifest.from_json/1` and verifying `renderer_file` bytes via `PackageImport.verify_artifact_digest/2` and `manifest.files`).
- [x] 1.2 Update `ServiceRadar.Catalog.SecretFreeValidator` so digest-verified `renderer_file` paths declared under `resources.dashboard_packages` bypass raw-string heuristic scanning while all JSON manifests and declarative pack files remain strictly secret-free.
- [x] 1.3 Extend `ServiceRadar.Catalog.DependencyChecker` to evaluate `dashboard_package_dependencies` (including implicit exact-version dependencies from `resources.dashboard_packages`) against `ServiceRadar.Dashboards.DashboardPackage` (`status == :enabled` and `verification_status == "verified"`), exposing `:dashboard_packages_loader` for DB-free unit tests and `dashboard_review_path: "/settings/dashboards/packages"`.
- [x] 1.4 Extend `ServiceRadar.Catalog.Reconciler` to enforce required dashboard package dependencies (blocking active install with `{:error, {:unsatisfied_dashboard_package_dependencies, ...}}`), resolve matched enabled `DashboardPackage` records, and reconcile managed `DashboardInstance` placements with provenance in `metadata["solution_pack"]`, drift/detach protection, route-ownership collision checks, and `resource_manifest["dashboard_packages"]` orphan handling.
- [x] 1.5 Update `ServiceRadar.Catalog.PackExporter` to preserve `dashboard_package_dependencies` without leaking instance UUIDs or secrets.
- [x] 1.6 Add unit tests for `PackManifest`, `SecretFreeValidator`, `DependencyChecker`, `Reconciler`, and `PackExporter` and register any new test file in `elixir/serviceradar_core/test/INTEGRATION_SOURCE_DISPOSITIONS.tsv`.

## 2. Web-NG Staging Service, REST API, and Guided Install UI (`web-ng`)
- [x] 2.1 Add `ServiceRadarWebNG.Catalog.stage_dashboard_packages/3` to stage bundled `resources.dashboard_packages` via `ServiceRadarWebNG.Dashboards.Packages.publish/3` (`enable_route: false`, `status: :staged`, `verification_status: "verified"`, pack provenance in `source_metadata`) outside DB transactions with RBAC checks (`catalog.packs.install` + `dashboards.packages.publish`) and OCSF audit events.
- [x] 2.2 Expose `POST /api/v2/catalog/packs/:slug/stage-dashboard-packages` in `ServiceRadarWebNGWeb.Api.SolutionPackController` and serialize `dashboard_package_dependencies` and `counts.dashboard_packages` in `ServiceRadarWebNG.Catalog`.
- [x] 2.3 Update `CatalogLive.Index` and `InstallWizardComponents` to evaluate and render Dashboard Package Dependencies in Step 2 (with a Stage Bundled Packages action, `/settings/dashboards/packages` review link, and Recheck button) and dashboard package instance rows in Step 3 Preview.
- [x] 2.4 Add Web-NG controller/service/LiveView tests covering staging RBAC, non-auto-enablement, dependency recheck, and install preview.

## 3. CLI Tooling (`@carverauto/serviceradar-cli`) and Documentation
- [x] 3.1 Update `js/cli/src/pack/validate.ts`, `build.ts`, and `index_cmd.ts` to allow `dashboard_packages/` paths, validate `dashboard_package_dependencies` and `resources.dashboard_packages`, verify `renderer.sha256` against bundled renderer files, and report `resource_counts.dashboard_packages`.
- [x] 3.2 Add tests in `js/cli/tests/pack.test.mjs` for valid bundled dashboard packages, digest mismatches, invalid dashboard manifests, and `dashboard_package_dependencies`.
- [x] 3.3 Update `docs/docs/solution-packs.md` documenting `dashboard_package_dependencies`, bundled `dashboard_packages/` staging, and admin approval workflow.

## 4. Verification
- [x] 4.1 Run `openspec validate add-solution-pack-dashboard-packages --strict`.
- [x] 4.2 Run targeted Elixir unit tests, `bazel test --config=remote //build/elixir_quality:quality_check`, and `bazel test --config=remote //js/cli:pack_test`.
- [ ] 4.3 Run `no-mistakes` review pipeline on the review host and open PR.

## ADDED Requirements

### Requirement: Solution Pack Dashboard Package Dependencies and Bundled Artifacts
The system SHALL support optional `dashboard_package_dependencies` and optional bundled `resources.dashboard_packages` entries in `pack_format_version: 1` Solution Pack manifests so packs can reference or carry `dashboard-browser-module-v1` or `dashboard-wasm-v1` SDK dashboard packages alongside checks, rules, and authored dashboards.
Each `dashboard_package_dependencies` entry MUST declare a reverse-DNS `dashboard_id`, a SemVer `version_constraint`, an optional `required` boolean (defaulting to `true`), and optional `DashboardInstance` binding fields (`route_slug`, `placement`, `name`, `settings`).
Each `resources.dashboard_packages` entry MUST declare `dashboard_id`, exact SemVer `version`, `manifest_file` under `dashboard_packages/`, and `renderer_file` under `dashboard_packages/`, and pack validation MUST verify `manifest_file` against `ServiceRadar.Dashboards.Manifest` and verify that `renderer_file` bytes match both `manifest.files` and `renderer.sha256`.

#### Scenario: Valid pack with bundled SDK dashboard package passes validation and builds deterministically
- **GIVEN** a `pack_format_version: 1` Solution Pack declaring `resources.dashboard_packages` with `dashboard_packages/asterisk/manifest.json` and `dashboard_packages/asterisk/renderer.js` whose SHA-256 matches both `renderer.sha256` and `manifest.files`
- **WHEN** the pack is validated by `ServiceRadar.Catalog.PackManifest.validate_pack_tree/2` or built by `serviceradar pack build`
- **THEN** validation succeeds and the resulting `.srpack` archive and catalog index include the bundled dashboard package files and `resource_counts.dashboard_packages`

#### Scenario: Bundled dashboard renderer digest mismatch is rejected
- **GIVEN** a Solution Pack declaring `resources.dashboard_packages` where `renderer_file` bytes do not match `renderer.sha256` in the bundled dashboard manifest
- **WHEN** the pack is validated by `PackManifest` or `serviceradar pack validate`
- **THEN** validation fails closed with a digest mismatch diagnostic and no dashboard package or pack resource is created

#### Scenario: Bundled dashboard manifest remains secret-free while digest-verified renderer JS is permitted
- **GIVEN** a Solution Pack containing a minified `dashboard_packages/example/renderer.js` and a `dashboard_packages/example/manifest.json`
- **WHEN** `SecretFreeValidator` validates the pack tree
- **THEN** a forbidden secret key or token literal inside `dashboard_packages/example/manifest.json` is rejected
- **AND** a digest-verified `renderer.js` declared in `resources.dashboard_packages` is not rejected by raw-string heuristic scanning

### Requirement: Dashboard Package Staging and Admin Approval Boundary
The system MUST enforce the same administrator trust boundary for Solution Pack SDK dashboard packages as for Wasm plugins: staging a bundled dashboard package from a Solution Pack MUST persist it in `platform.dashboard_packages` with `status: :staged` and `enable_route: false`, MUST NEVER auto-enable executable browser-module renderers during pack installation, and MUST block active pack installation until every required dashboard package dependency is matched by a `DashboardPackage` with `status: :enabled` and `verification_status: "verified"`.
Staging bundled dashboard packages MUST be exposed through an authenticated, RBAC-protected HTTP API (`POST /api/v2/catalog/packs/:slug/stage-dashboard-packages`, requiring `catalog.packs.install` and `dashboards.packages.publish`) backed by a shared domain service that performs JetStream Object Store writes outside database transactions and emits redacted OCSF audit events.

#### Scenario: Staging a bundled dashboard package leaves it staged for admin approval
- **GIVEN** a Solution Pack carrying a bundled `dashboard-browser-module-v1` package `io.serviceradar.example-dashboard@0.1.0` not yet published in the cluster
- **WHEN** an authorized operator stages bundled dashboard packages via `POST /api/v2/catalog/packs/:slug/stage-dashboard-packages` or the Guided Install Wizard
- **THEN** the renderer artifact is stored in JetStream Object Store and `platform.dashboard_packages` records `status: :staged` and `verification_status: "verified"` with Solution Pack provenance in `source_metadata`
- **AND** no enabled `DashboardInstance` route is activated and active pack installation reports `:staged_approval_required` pointing to `/settings/dashboards/packages`

#### Scenario: Missing or staged required dashboard package blocks active pack installation
- **GIVEN** a Solution Pack with a required `dashboard_package_dependencies` entry or bundled `resources.dashboard_packages` entry whose `DashboardPackage` is missing or `:staged`
- **WHEN** an operator attempts active installation (`dry_run: false`, `install_paused: false`)
- **THEN** `ServiceRadar.Catalog.Reconciler` refuses installation with `{:error, {:unsatisfied_dashboard_package_dependencies, ...}}`
- **AND** no checks, rules, authored dashboards, or dashboard instances are created or modified

### Requirement: Managed Dashboard Package Instance Reconciliation
The system SHALL reconcile declared `route_slug` placements from satisfied `dashboard_package_dependencies` and `resources.dashboard_packages` into `ServiceRadar.Dashboards.DashboardInstance` records stamped with pack provenance (`pack_id`, `pack_version`, `managed`, `template_fingerprint`, `parameter_overrides`) in `metadata["solution_pack"]`, preserving `owner_id`, `visibility`, and `is_default` across upgrades, protecting diverged or detached instances, and refusing to overwrite an unrelated dashboard's route slug.

#### Scenario: Installing a pack after admin approval binds the managed dashboard route
- **GIVEN** a Solution Pack referencing `io.serviceradar.example-dashboard` (`>= 0.1.0`) with `route_slug: "example-ops"` and `placement: "dashboard"` where `io.serviceradar.example-dashboard@0.1.0` is `status: :enabled` and `verification_status: "verified"`
- **WHEN** an authorized operator installs the pack
- **THEN** the reconciler creates an enabled `DashboardInstance` at route `"example-ops"` linked to the approved `DashboardPackage` with `metadata["solution_pack"]` provenance and records the binding in `InstalledSolutionPack.resource_manifest["dashboard_packages"]`

#### Scenario: Upgrading a pack preserves diverged or detached dashboard instances and blocks route hijacking
- **GIVEN** an existing `DashboardInstance` at `route_slug: "example-ops"` that was detached (`managed: false`) or is owned by a different `dashboard_id`
- **WHEN** a Solution Pack targeting `route_slug: "example-ops"` is upgraded or installed
- **THEN** a detached or structurally diverged managed instance is preserved unless `decisions["dashboard_package:example-ops"]` is `:reset_to_upstream`
- **AND** an unrelated `DashboardInstance` bound to a different `dashboard_id` causes reconciliation to fail closed with a route conflict error

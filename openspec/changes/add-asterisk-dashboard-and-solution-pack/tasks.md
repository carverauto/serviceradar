## 1. Specification & Design
- [x] 1.1 Write OpenSpec proposal, design, delta spec, and task list under `openspec/changes/add-asterisk-dashboard-and-solution-pack/`.
- [x] 1.2 Validate OpenSpec change strictly (`openspec validate add-asterisk-dashboard-and-solution-pack --strict`).

## 2. Asterisk PBX SDK Dashboard (`demo/asterisk-pbx-dashboard/`)
- [x] 2.1 Create `package.json`, `dashboard.config.mjs`, `src/asterisk.js`, `src/main.jsx`, `sample-frames.json`, `sample-settings.json`, and `README.md` with 100% synthetic RFC 5737 data.
- [x] 2.2 Build `dist/manifest.json` and `dist/renderer.js` (`dashboard-browser-module-v1`, ASCII-clean, exact SHA-256) and verify against `ServiceRadar.Dashboards.Manifest.from_json/1`.

## 3. Built-in Solution Pack (`elixir/serviceradar_core/priv/solution_packs/asterisk-pbx-monitoring/`)
- [x] 3.1 Create `checks/sip-signaling-health.json` and `checks/ari-endpoint-availability.json`.
- [x] 3.2 Create `rules/asterisk-sip-down-alert.json`, `rules/asterisk-sip-degraded-alert.json`, and `rules/asterisk-endpoints-degraded-alert.json`.
- [x] 3.3 Create `dashboards/asterisk-pbx-overview.json`, `assets/architecture.svg`, and ASCII-only `README.md`.
- [x] 3.4 Copy built `manifest.json` and `renderer.js` into `dashboard_packages/asterisk-pbx/`.
- [x] 3.5 Create `manifest.json` with `required: true` bundled dashboard package, `plugin_dependencies`, typed `config` parameters, and exact lowercase SHA-256 `files` table.

## 4. Tests & Verification
- [x] 4.1 Update `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs` and `elixir/serviceradar_core/test/serviceradar/catalog/pack_format_and_archive_test.exs`.
- [x] 4.2 Validate pack tree with CLI (`serviceradar pack validate`) and run `bazel test --config=remote //js/cli:pack_test`.
- [x] 4.3 Run Elixir formatting and remote RBE verification targets (`//build/contracts:*`, `//build/elixir_quality:quality_check`, `//elixir/serviceradar_core:unit_tests_serviceradar_other`).
- [x] 4.4 Confirm `git status --short` has no untracked `node_modules/` or temporary artifacts and `git diff --check` is clean.

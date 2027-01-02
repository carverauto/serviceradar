## 1. OpenSpec Proposal & Contracts
- [x] 1.1 Create and validate OpenSpec change `add-tryfi-collar-monitoring` (`proposal.md`, `design.md`, `tasks.md`, `specs/tryfi-plugin/spec.md`, `specs/solution-packs-catalog/spec.md`).

## 2. TryFi Go WASM Plugin (`go/cmd/wasm-plugins/tryfi/`)
- [x] 2.1 Create `plugin.yaml` (registering unified CNPG `integrations.credential_profiles` for `provider: tryfi`, `producer_schedules` with `form_urlencoded` grant on `POST https://api.tryfi.com/auth/login`, `signal_schemas` for `com.carverauto.tryfi.alert`, and `alert_rules` for geofence breach, lost mode, and low battery), `config.schema.json`, schemas/display contracts, `go.mod`, `go.sum`, vendored `serviceradar-sdk-go/v2`, and `BUILD.bazel`.
- [x] 2.2 Implement `main.go`, `client.go`, and `geofence.go` with modern null-safe TryFi GraphQL polling, single 401/Unauthorized re-auth, Haversine circle + ray-casting polygon geofence evaluation, secret/cookie scrubbing, `serviceradar.metric.v1` telemetry emission, and scoped OCSF condition events with `condition_scope_complete`.
- [x] 2.3 Add separated unit tests (`main_test.go`, `client_test.go`, `geofence_test.go`) covering all documented `pytryfi`/`hass-tryfi` edge cases and geofence geometry, plus compiled WASI runtime tests in `build/wasm_plugins/tryfi_runtime_test.go`.
- [x] 2.4 Register the plugin build/test targets in `build/wasm_plugins/BUILD.bazel` and `elixir/serviceradar_core/BUILD.bazel` and add `README.md`.

## 3. TryFi Map Dashboard (`demo/tryfi-pet-map/`) & Built-in Solution Pack
- [x] 3.1 Create `demo/tryfi-pet-map/` (`package.json`, `dashboard.config.mjs`, `src/main.jsx`, synthetic `sample-frames.json` / `sample-settings.json`, `README.md`) using `@carverauto/serviceradar-dashboard-sdk` with Mapbox/deck.gl `PolygonLayer`, `PathLayer`, `ScatterplotLayer`, and `useMapPopup`.
- [x] 3.2 Build verified `manifest.json` + `renderer.js` (`dashboard-browser-module-v1`) and bundle into `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/` alongside `manifest.json`, `checks/*.json`, `rules/*.json`, `dashboards/tryfi-pet-overview.json`, `assets/architecture.svg`, and `README.md`.
- [x] 3.3 Update `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs` and validate the pack with both `serviceradar pack validate` and Elixir `BuiltinPacks`.

## 4. Verification & Delivery
- [x] 4.1 Run `openspec validate add-tryfi-collar-monitoring --strict`.
- [x] 4.2 Run Bazel RBE tests (`//go/cmd/wasm-plugins/tryfi/...`, `//build/wasm_plugins:tryfi_runtime_test`, `//elixir/serviceradar_core:unit_tests_serviceradar_other`, `//build/elixir_quality:quality_check`, `//js/cli:pack_test`, and contract registration tests).
- [ ] 4.3 Run `no-mistakes` with `--yes` on the review host and open PR.

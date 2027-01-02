# Change: Add TryFi Dog Collar GPS & Geofence Monitoring Plugin, Map Dashboard, and Solution Pack

## Why
ServiceRadar operators want end-to-end monitoring for TryFi (`tryfi.com`) GPS dog collars — tracking live pet locations, charging bases, battery, connectivity, daily steps, and sleep/rest stats — along with an interactive map dashboard showing allowed geofence zones and automatic events/alerts when a dog leaves its allowed zone or enters `LOST_DOG` mode. Because TryFi has no official SDK, community integrations (`pytryfi`, `hass-tryfi`) have suffered from deprecated GraphQL fields, nullability crashes, 401 session-expiry loops, overwritten server timestamps, and Sentry DNS hammering; building a clean, Go TinyGo WASI plugin directly against TryFi's current GraphQL API with unified CNPG credential rules and a bundled `@carverauto/serviceradar-dashboard-sdk` map Solution Pack solves all of these cleanly.

## What Changes
- Add a compact Go TinyGo WASI monitoring plugin (`go/cmd/wasm-plugins/tryfi/`, ~500 LOC across `main.go`, `client.go`, `geofence.go`, with tests separated in `*_test.go` and compiled WASI runtime coverage in `build/wasm_plugins/tryfi_runtime_test.go`) built on `serviceradar-sdk-go/v2`.
- Register a unified CNPG credential profile (`provider: tryfi`, `credential_kind: username_password`) in `go/cmd/wasm-plugins/tryfi/plugin.yaml` using the existing host `form_urlencoded` credential broker grant scoped strictly to `POST https://api.tryfi.com:443/auth/login` so the plugin never stores or receives plaintext passwords.
- Implement modern, null-safe TryFi GraphQL polling avoiding documented `pytryfi`/`hass-tryfi` regressions: `userHouseholds` multi-household support, `restFeed(cursor: null, period: DAY)` (not removed `restSummaryFeed`), no removed `homeCityState`/`walksVersion`/`batteryHealth`, graceful handling of collarless pets (`device == null`), null base positions, empty walk paths, `UnavailableRestSummaryData`, hardware variants (Series 3+/Ultra/Mini), preserved server timestamps, single re-auth on 401/403 or GraphQL `Unauthorized` without tight-looping, strict HTTP timeouts, and `allowed_domains: [api.tryfi.com]` (zero third-party telemetry).
- Implement hybrid geofence evaluation combining Fi's `OngoingRest.place`/`areaName`/`LOST_DOG` mode with operator-configured allowed zones (circle `{center_lat, center_lon, radius_m}` and polygon `[[lon, lat], ...]`, accounting for GPS `errorRadius`), emitting `serviceradar.metric.v1` timeseries metrics and scoped OCSF condition events (`com.carverauto.tryfi.alert`, with `condition_scope_complete` + `active_condition_keys` so the agent debouncer automatically synthesizes `level: ok` clears on return) plus disabled-by-default `alert_rules` in `plugin.yaml`.
- Build a custom interactive Mapbox/deck.gl dashboard (`demo/tryfi-pet-map/`) using `@carverauto/serviceradar-dashboard-sdk` (`PolygonLayer` for allowed zones, `PathLayer` for walk paths, `ScatterplotLayer` for live collars and charging bases, `useMapPopup` pet cards, geofence breach alerts) and ship a built-in Solution Pack (`elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/`) bundling the verified SDK dashboard package (`resources.dashboard_packages`), declarative checks, and `StatefulAlertRule` templates.

## Impact
- Affected specs: `tryfi-plugin` (new), `solution-packs-catalog`
- Affected code:
  - `go/cmd/wasm-plugins/tryfi/{main,client,geofence}.go`, `go/cmd/wasm-plugins/tryfi/{main,client,geofence}_test.go`, `plugin.yaml`, `config.schema.json`, `BUILD.bazel`, `README.md`
  - `build/wasm_plugins/tryfi_runtime_test.go` and `build/wasm_plugins/BUILD.bazel`
  - `demo/tryfi-pet-map/` (`dashboard.config.mjs`, `src/main.jsx`, `package.json`, sample fixtures)
  - `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/` (including bundled `dashboard_packages/tryfi-map/{manifest.json,renderer.js}`)
  - `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs`

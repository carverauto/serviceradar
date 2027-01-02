## Context
TryFi (`api.tryfi.com`) exposes an unofficial authentication endpoint (`POST /auth/login`, `application/x-www-form-urlencoded` with `email` and `password` returning session cookies) and a GraphQL API (`POST /graphql`, `application/json`). Community Python integrations (`sbabcock23/pytryfi`, `sbabcock23/hass-tryfi`, `tryfi/hass-tryfi`) document several breaking schema changes and production failure modes that must be designed out up front:
- Removed/deprecated GraphQL fields: `restSummaryFeed` (replaced by `restFeed(cursor: null, period: DAY)`), `homeCityState` (replaced by `homeLocation`), `walksVersion`, and `batteryHealth`.
- Nullability crashes: pets without collars (`pet.device == null`), bases with `position == null`, `OngoingWalk` with empty `positions`, `ConnectedToUser` with null `firstName`/`lastName`, and `UnavailableRestSummaryData`.
- Auth/session pitfalls: HTTP 200 login responses carrying JSON `error.message`, expiring cookies needing single re-authentication on HTTP 401/403 or GraphQL `Unauthorized`, and per-collar GraphQL `Unauthorized` errors that must not cause tight-loop re-login storms.
- Data fidelity and safety: preserving server `lastReportTimestamp`/`infoLastUpdated` (never overwriting with `time.Now()`), scaling `temperature / 100`, computing effective LED state (`ledEnabled && now < ledOffAt`), enforcing strict HTTP timeouts, keeping read-only polling (never issuing `LOST_DOG` mutations), and disallowing any non-`api.tryfi.com` domains (eliminating Sentry DNS spam).

## Goals / Non-Goals
- Goals:
  - Keep production Go plugin code in a dedicated module (`main.go`, `client.go`, `geofence.go`) with separated `*_test.go` unit tests and compiled WASI runtime tests in `build/wasm_plugins/tryfi_runtime_test.go`.
  - Zero plaintext credentials in plugin config or storage: authenticate via unified CNPG `username_password` credential rules (`integrations.credential_profiles`, `provider: tryfi`) using the agent host's existing `form_urlencoded` credential broker grant (`method: POST`, `host: api.tryfi.com`, `path: /auth/login`, `field_username: email`, `field_password: password`) and `ResponseMode: "envelope"` cookie extraction.
  - Zero agent host runtime changes required.
  - Evaluate geofences locally and track each alert condition independently using the [scoped condition contract](specs/tryfi-plugin/spec.md#requirement-hybrid-geofence-evaluation-and-scoped-ocsf-condition-alerting).
  - Ship a `@carverauto/serviceradar-dashboard-sdk` Mapbox/deck.gl dashboard (`io.serviceradar.tryfi-pet-map`, `placement: "map"`) bundled in built-in Solution Pack `io.serviceradar.tryfi-pet-tracking` using the Solution Pack dashboard package contract.
- Non-Goals:
  - Issuing mutating TryFi GraphQL actions (activating `LOST_DOG` mode, toggling collar LED, or adding WiFi credentials) in v0.1.0.
  - Writing metrics or events directly to CNPG or StarRocks (all telemetry/events flow via SDK `EmitTelemetry` -> agent -> NATS JetStream -> `rust/telemetry-writer`).

## Decisions
- Decision 1: Language & SDK - Go + `serviceradar-sdk-go/v2` (TinyGo WASI).
  - Matches `starlink-cloud` and `asterisk` first-party WASM plugins, gives native `sdk.HTTPRequest` with `ResponseMode: "envelope"` (`SetCookies`), `CredentialGrant`, `sdk.EmitTelemetry`, and compiled WASI runtime tests under `build/wasm_plugins/`.
- Decision 2: Credential Broker Contract - `form_urlencoded` on `/auth/login` + non-injecting `/graphql` grant with `Cookie` header.
  - The [plugin manifest](../../../go/cmd/wasm-plugins/tryfi/plugin.yaml) defines the credential profile, schedule cadence and endpoint grants.
  - The plugin sends an empty form body to `POST https://api.tryfi.com/auth/login` with `ResponseMode: "envelope"`, the agent host matches the request against the `tryfi_login` grant's `allow` rule and injects `email`/`password`, and the plugin extracts `Set-Cookie` name=value pairs for `Cookie:` on `POST https://api.tryfi.com/graphql` (authorized by `tryfi_graphql` with zero credential injection). Cookie values and `sessionId` are scrubbed from all logs, results, and errors.
- Decision 3: Hybrid Geofence Evaluation & Scoped Condition Debouncing.
  - The [plugin configuration guide](../../../go/cmd/wasm-plugins/tryfi/README.md#configuration) describes the zone shapes and pet filters.
  - For walks, use the last reported position. For rests, use the activity position and fall back to `place.position` if necessary. The plugin records `areaName` as a metric tag.
  - Expand each configured boundary by the smaller of the reported GPS error and the zone's buffer. Use Haversine distance for circles and ray casting plus distance to the nearest edge for polygons.
  - Evaluate lost-dog mode and low battery even when location is unavailable. The agent uses the active keys from each complete household snapshot to clear resolved conditions.
- Decision 4: Telemetry Schema (`serviceradar.metric.v1`, `service_name: "tryfi"`, `service_type: "pet_tracker"`).
  - [buildHouseholdTelemetry](../../../go/cmd/wasm-plugins/tryfi/main.go) defines the gauges, units and attributes. Missing observations are omitted so that an unavailable reading cannot be mistaken for zero. Pet samples use `lastReportTimestamp` and base samples use `infoLastUpdated` when available.
- Decision 5: Map Dashboard & Built-in Solution Pack.
  - `demo/tryfi-pet-map/` builds a `dashboard-browser-module-v1` React+deck.gl dashboard (`io.serviceradar.tryfi-pet-map`, capabilities `["srql.execute", "map.basemap.read"]`) rendering allowed geofence zones (`PolygonLayer`), walk trails (`PathLayer`), live pet/base markers (`ScatterplotLayer`), interactive popups (`useMapPopup`), and pet status/alert cards.
  - `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/` (`io.serviceradar.tryfi-pet-tracking`) declares `plugin_dependencies: [tryfi >= 0.1.0]`, `credential_slots` (`tryfi_account`, `provider: "tryfi"`, `role: "username_password"`), bundled `resources.dashboard_packages` (`dashboard_packages/tryfi-map/{manifest.json,renderer.js}`, `route_slug: "tryfi-map"`, `placement: "map"`), declarative checks, and `StatefulAlertRule` alert templates (geofence breach, lost-dog mode, low battery).

## Risks / Trade-offs
- Unofficial TryFi GraphQL schema may evolve again -> Mitigated by decoding optional fields with presence checks, isolating per-pet parse errors so one pet never breaks household polling, and omitting deprecated fields.
- GPS jitter near yard boundaries can cause noisy geofence alerts -> Mitigated by configurable `error_radius_buffer_m`, `StatefulAlertRule` window/cooldown settings, and agent-side condition debouncing.
- Built-in pack bundles a compiled JS map dashboard -> Stays well under `PackArchive` 25 MB compressed / 64 MB uncompressed limits and enforces explicit admin approval at `/settings/dashboards/packages`.

## Migration Plan
No database migrations required. The plugin registers its credential profile via `plugin.yaml`, and the built-in Solution Pack appears offline in the Catalog Gallery for Guided Install without auto-seeding or auto-approving executable artifacts.

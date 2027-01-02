## Context
TryFi (`api.tryfi.com`) exposes an unofficial authentication endpoint (`POST /auth/login`, `application/x-www-form-urlencoded` with `email` and `password` returning session cookies) and a GraphQL API (`POST /graphql`, `application/json`). Community Python integrations (`sbabcock23/pytryfi`, `sbabcock23/hass-tryfi`, `tryfi/hass-tryfi`) document several breaking schema changes and production failure modes that must be designed out up front:
- Removed/deprecated GraphQL fields: `restSummaryFeed` (replaced by `restFeed(cursor: null, period: DAY)`), `homeCityState` (replaced by `homeLocation`), `walksVersion`, and `batteryHealth`.
- Nullability crashes: pets without collars (`pet.device == null`), bases with `position == null`, `OngoingWalk` with empty `positions`, `ConnectedToUser` with null `firstName`/`lastName`, and `UnavailableRestSummaryData`.
- Auth/session pitfalls: HTTP 200 login responses carrying JSON `error.message`, expiring cookies needing single re-authentication on HTTP 401/403 or GraphQL `Unauthorized`, and per-collar GraphQL `Unauthorized` errors that must not cause tight-loop re-login storms.
- Data fidelity and safety: preserving server `lastReportTimestamp`/`infoLastUpdated` (never overwriting with `time.Now()`), scaling `temperature / 100`, computing effective LED state (`ledEnabled && now < ledOffAt`), enforcing strict HTTP timeouts, keeping read-only polling (never issuing `LOST_DOG` mutations), and disallowing any non-`api.tryfi.com` domains (eliminating Sentry DNS spam).

## Goals / Non-Goals
- Goals:
  - Keep production Go plugin code compact (~500 LOC across `main.go`, `client.go`, `geofence.go`) with separated `*_test.go` unit tests and compiled WASI runtime tests in `build/wasm_plugins/tryfi_runtime_test.go`.
  - Zero plaintext credentials in plugin config or storage: authenticate via unified CNPG `username_password` credential rules (`integrations.credential_profiles`, `provider: tryfi`) using the agent host's existing `form_urlencoded` credential broker grant (`method: POST`, `host: api.tryfi.com`, `path: /auth/login`, `field_username: email`, `field_password: password`) and `ResponseMode: "envelope"` cookie extraction.
  - Zero agent host runtime changes required.
  - Accurate local geofence evaluation (Haversine circle + ray-casting polygon, with configurable `error_radius_buffer_m`) combined with Fi's `areaName`/`OngoingRest.place`/`LOST_DOG` state, emitting both `serviceradar.metric.v1` telemetry and scoped OCSF condition events (`unmapped.condition_key` + `condition_scope_complete` + `active_condition_keys`) so `plugin_condition_debounce.go` suppresses duplicate alerts and synthesizes `level: ok` clears on return.
  - Ship a `@carverauto/serviceradar-dashboard-sdk` Mapbox/deck.gl dashboard (`io.serviceradar.tryfi-pet-map`, `placement: "map"`) bundled in built-in Solution Pack `io.serviceradar.tryfi-pet-tracking` using the Solution Pack dashboard package support landed in PR #8420.
- Non-Goals:
  - Issuing mutating TryFi GraphQL actions (activating `LOST_DOG` mode, toggling collar LED, or adding WiFi credentials) in v0.1.0.
  - Writing metrics or events directly to CNPG or StarRocks (all telemetry/events flow via SDK `EmitTelemetry` -> agent -> NATS JetStream -> EventWriter).

## Decisions
- Decision 1: Language & SDK — Go + `serviceradar-sdk-go/v2` (TinyGo WASI).
  - Matches `starlink-cloud` and `asterisk` first-party WASM plugins, gives native `sdk.HTTPRequest` with `ResponseMode: "envelope"` (`SetCookies`), `CredentialGrant`, `sdk.EmitTelemetry`, and compiled WASI runtime tests under `build/wasm_plugins/`.
- Decision 2: Credential Broker Contract — `form_urlencoded` on `/auth/login` + non-injecting `/graphql` grant with `Cookie` header.
  - `plugin.yaml` declares `integrations.credential_profiles` (`provider: tryfi`, `credential_kind: username_password`, `purposes: [inventory_telemetry]`, `scope_types: [agent]`, `provisioning.mode: producer_schedule`) and `producer_schedules` (`tryfi.telemetry.collect`, default cadence `120s`, min `60s`) with a `tryfi_login` grant using `inject.type: form_urlencoded` (`method: POST`, `host: api.tryfi.com`, `path: /auth/login`, `field_username: email`, `field_password: password`) plus a non-injecting `tryfi_graphql` grant (`method: POST`, `host: api.tryfi.com`, `path: /graphql`, no `inject`).
  - The plugin sends an empty form body to `POST https://api.tryfi.com/auth/login` with `ResponseMode: "envelope"`, the agent host matches the request against the `tryfi_login` grant's `allow` rule and injects `email`/`password`, and the plugin extracts `Set-Cookie` name=value pairs for `Cookie:` on `POST https://api.tryfi.com/graphql` (authorized by `tryfi_graphql` with zero credential injection). Cookie values and `sessionId` are scrubbed from all logs, results, and errors.
- Decision 3: Hybrid Geofence Evaluation & Scoped Condition Debouncing.
  - Operators configure `allowed_zones` in schedule settings: each zone has `id`, `name`, optional `pet_ids` filter, optional `error_radius_buffer_m` (default `0`, capped at `500`), and either circle `{center_lat, center_lon, radius_m}` or polygon `{polygon: [[lon, lat], ...]}` (min 3 vertices).
  - For each pet with a valid collar position `(lat, lon)`, the plugin evaluates all applicable configured zones (falling back to Fi's base position + default `home_radius_m` if no explicit zones are configured and a base has valid coordinates):
    - A pet is `in_allowed_zone = true` if inside ANY applicable zone (distance <= `radius_m + min(error_radius, error_radius_buffer_m)` for circles, or point-in-polygon / within buffer distance of polygon edges).
    - When `in_allowed_zone == false`, emits OCSF event (`subject_prefix: tryfi.alert`, `class_uid: 1008`, `type_uid: 100801`) with `unmapped.condition_key: "tryfi:<pet_id>:geofence"`, `unmapped.condition_scope: "tryfi:<household_id>"`, `unmapped.level: "critical"`, plus pet/zone/coordinate/distance attributes.
    - Also emits scoped conditions for `tryfi:<pet_id>:lost_mode` (`critical`) and `tryfi:<pet_id>:low_battery` (`warning` / `critical`).
    - Closes every successful household poll with `condition_scope_complete: "tryfi:<household_id>"` and non-nil `active_condition_keys` so the agent debouncer automatically emits `level: ok` recovery events when a dog returns inside an allowed zone.
- Decision 4: Telemetry Schema (`serviceradar.metric.v1`, `service_name: "tryfi"`, `service_type: "pet_tracker"`).
  - Per-pet gauges (attributed with `pet_id`, `pet_name`, `household_id`, `area_name`, `activity_type`, `connection_type`, `zone_name`, `latitude`, `longitude`):
    - `tryfi.pet.in_allowed_zone` (`1` or `0`), `tryfi.pet.distance_outside_zone_m` (`m`), `tryfi.pet.latitude` (`deg`), `tryfi.pet.longitude` (`deg`), `tryfi.pet.error_radius_m` (`m`), `tryfi.pet.battery_percent` (`%`), `tryfi.pet.signal_strength_percent` (`%`), `tryfi.pet.daily_steps` (`1`), `tryfi.pet.daily_distance_m` (`m`), `tryfi.pet.sleep_seconds` (`s`), `tryfi.pet.nap_seconds` (`s`), `tryfi.pet.lost_mode` (`1` or `0`), `tryfi.pet.location_age_seconds` (`s`).
  - Per-base gauges (`base_id`, `base_name`, `household_id`, `latitude`, `longitude`): `tryfi.base.online` (`1` or `0`).
- Decision 5: Map Dashboard & Built-in Solution Pack.
  - `demo/tryfi-pet-map/` builds a `dashboard-browser-module-v1` React+deck.gl dashboard (`io.serviceradar.tryfi-pet-map`, capabilities `["srql.execute", "map.basemap.read"]`) rendering allowed geofence zones (`PolygonLayer`), walk trails (`PathLayer`), live pet/base markers (`ScatterplotLayer`), interactive popups (`useMapPopup`), and pet status/alert cards.
  - `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/` (`io.serviceradar.tryfi-pet-tracking`) declares `plugin_dependencies: [tryfi >= 0.1.0]`, `credential_slots` (`tryfi_account`, `provider: "tryfi"`, `role: "username_password"`), bundled `resources.dashboard_packages` (`dashboard_packages/tryfi-map/{manifest.json,renderer.js}`, `route_slug: "tryfi-map"`, `placement: "map"`), declarative checks, and `StatefulAlertRule` alert templates (geofence breach, lost-dog mode, low battery).

## Risks / Trade-offs
- Unofficial TryFi GraphQL schema may evolve again -> Mitigated by decoding optional fields defensively with pointer types, isolating per-pet parse errors so one pet never breaks household polling, and omitting deprecated fields.
- GPS jitter near yard boundaries can cause noisy geofence alerts -> Mitigated by configurable `error_radius_buffer_m`, `StatefulAlertRule` window/cooldown settings, and agent-side condition debouncing.
- Built-in pack bundles a compiled JS map dashboard -> Stays well under `PackArchive` 25 MB compressed / 64 MB uncompressed limits and enforces explicit admin approval at `/settings/dashboards/packages`.

## Migration Plan
No database migrations required. The plugin registers its credential profile via `plugin.yaml`, and the built-in Solution Pack appears offline in the Catalog Gallery for Guided Install without auto-seeding or auto-approving executable artifacts.

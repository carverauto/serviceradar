# TryFi Pet Tracker Plugin

TinyGo WASI plugin (`id: tryfi`) that polls TryFi GPS dog collars and charging
bases from `https://api.tryfi.com` using a host-injected `username_password`
credential rule (`provider: tryfi`, with `tryfi_login` injecting
`form_urlencoded` credentials strictly on `POST https://api.tryfi.com:443/auth/login`
and `tryfi_graphql` authorizing `POST https://api.tryfi.com:443/graphql`
without credential injection).

## Capabilities

- Read-only modern TryFi GraphQL polling across `currentUser.userHouseholds`
  (`ongoingActivity`, `currentActivitySummary(period: DAILY)`, and
  `restFeed(cursor: null, period: DAY)`).
- Null-safe decoding for collarless pets (`device: null`), null base positions,
  empty walk paths, null user names, and `UnavailableRestSummaryData`.
- Single re-authentication on HTTP 401/403 or top-level GraphQL auth errors;
  per-pet authorization errors produce a warning without another login.
- Emits `serviceradar.metric.v1` gauges (`tryfi.pet.*`, `tryfi.base.online`)
  and scoped OCSF condition events (`com.carverauto.tryfi.alert`, closed by
  `condition_scope_complete` with `active_condition_keys`).
- Ships disabled-by-default `alert_rules` for geofence breach, `LOST_DOG` mode,
  and low battery.

## Configuration

Never place passwords, emails, or cookies in plugin config. Credentials are
managed in ServiceRadar's unified credential rules and injected only into
`POST /auth/login` by the agent host.

Set `allowed_zones` on the `tryfi.telemetry.collect` schedule. Each entry must
specify exactly one shape, either a circle with `center_lat`, `center_lon` and
`radius_m`, or a `polygon` with at least three `[longitude, latitude]` pairs.
An invalid shape rejects the configuration. See the [configuration schema](config.schema.json)
for coordinate and radius limits.

Use `pet_ids` to restrict a zone to specific collars. A pet is inside if any
applicable zone contains its position. Set `error_radius_buffer_m` to allow
for GPS uncertainty up to that distance. If no zone applies, the plugin uses
`home_radius_m` around the first household base with valid coordinates.

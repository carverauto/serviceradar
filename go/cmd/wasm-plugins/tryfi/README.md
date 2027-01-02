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
  per-pet authorization errors are skipped without retrying.
- Hybrid geofence evaluation supporting circle (`center_lat`, `center_lon`,
  `radius_m`) and polygon (`[[lon, lat], ...]`) allowed zones with GPS
  `error_radius_buffer_m`, falling back to the household charging base and
  `home_radius_m` when no explicit zone applies.
- Emits `serviceradar.metric.v1` gauges (`tryfi.pet.*`, `tryfi.base.online`)
  and scoped OCSF condition events (`com.carverauto.tryfi.alert`, closed by
  `condition_scope_complete` with `active_condition_keys`).
- Ships disabled-by-default `alert_rules` for geofence breach, `LOST_DOG` mode,
  and low battery.

## Configuration

Never place passwords, emails, or cookies in plugin config. Credentials are
managed in ServiceRadar's unified credential rules and injected only into
`POST /auth/login` by the agent host.

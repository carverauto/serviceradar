# TryFi Pet Tracking & Geofences

ServiceRadar Solution Pack (`io.serviceradar.tryfi-pet-tracking`) for monitoring
TryFi GPS dog collars, charging bases, battery health, activity, and allowed
geofence zones.

## Requirements

- The `tryfi` WASM plugin (`>= 0.1.0`), assigned to an agent with outbound
  access to `api.tryfi.com`.
- A reusable `username_password` credential bound to provider `tryfi` through
  the unified credentials settings area (`tryfi_account` slot). The pack never
  stores plaintext credentials.

## Configuration

- `low_battery_warn_pct` (integer, default `20`, range `5`-`50`) -- Warning
  threshold for collar battery percentage.
- `low_battery_crit_pct` (integer, default `10`, range `1`-`30`) -- Critical
  threshold for collar battery percentage.
- `dashboard_title` (string, default `"TryFi Pet Map & Geofences"`) -- Display
  name for the bundled interactive map dashboard.

## Checks (2)

- `tryfi-geofence-posture` -- Checks `tryfi.pet.in_allowed_zone` over the last
  hour and flags when any tracked collar leaves its allowed zone.
- `tryfi-collar-battery-posture` -- Compares the lowest recent
  `tryfi.pet.battery_percent` against `low_battery_warn_pct` and
  `low_battery_crit_pct`.

## Alert Rules (3)

- `tryfi_geofence_breach` (enabled, critical) -- Matches `tryfi.alert` events
  with `alert=geofence_breach` and `level=critical`; recovers on `level=ok`.
- `tryfi_lost_dog_mode` (enabled, critical) -- Matches `tryfi.alert` events with
  `alert=lost_mode` and `level=critical`; recovers on `level=ok`.
- `tryfi_collar_low_battery` (paused, warning) -- Matches
  `tryfi-collar-battery-posture` transitions to `degraded` or `down`; recovers
  on `healthy`.

## Dashboards

- `tryfi-pet-overview` -- Portable grid dashboard fallback showing check
  verdicts, recent geofence status, collar battery, and daily steps.
- `io.serviceradar.tryfi-pet-map` (bundled dashboard package, placement `map`,
  route slug `tryfi-map`) -- Interactive Mapbox and deck.gl map showing allowed
  geofence polygons/circles, walk trails, live collar markers, charging bases,
  and breach alerts. Bundled renderer artifacts require explicit administrator
  approval at `/settings/dashboards/packages` before route binding.

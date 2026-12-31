## Context
ServiceRadar already enables PostGIS 3.6.2 in CNPG and maintains `platform.ocsf_devices.location` (`geography(Point, 4326)`) via trigger `device_location_sync` (`20261006090001_add_device_location_geography.exs`) whenever `metadata->>'latitude'` and `metadata->>'longitude'` are valid WGS84 coordinates. Currently, that trigger requires both `lat != 0` and `lon != 0`, which drops valid pins on the equator `(0, lon)` or prime meridian `(lat, 0)`. The web frontend already bundles `mapbox-gl`, `@deck.gl/*`, `MapboxSettings`, and `MapboxLocationPicker.js`. However, coordinates are currently write-only at the database layer (populated only by the Starlink plugin) and invisible to operators, SRQL queries, API consumers, and dashboard packages.

## Goals / Non-Goals
- Goals:
  - Make device geo coordinates first-class across Ash, CNPG/PostGIS, SRQL, REST API, Device Details UI, and IPAM sync sources.
  - Preserve operator manual coordinate overrides when IPAM sync runs, while allowing automatic coordinate sync when not manually pinned.
  - Enable an Observium-parity geographic Backbone NetMap built cleanly on `@carverauto/serviceradar-dashboard-sdk` with utilization/error overlays and historical replay.
- Non-Goals:
  - Replacing Topology God View's non-geographic force/hierarchical atlas layout; NetMap complements God View as a geographic backbone view and SDK dashboard package.
  - Building a new custom map tile server (reuse existing `MapboxSettings` and token-free fallback basemap).

## Decisions
- Decision: Keep `platform.ocsf_devices.location` (`geography(Point, 4326)`) + GiST index as the single PostGIS spatial column, synced from canonical `latitude`/`longitude` metadata and explicit `location_source` (`manual | netbox | armis | starlink | snmp`), and migrate `platform.sync_device_location()` to reject only Null Island `(0, 0)` (`NOT (lat = 0 AND lon = 0)`) rather than `lat != 0 AND lon != 0`, including a one-time migration backfill reconciling pre-existing `platform.ocsf_devices` rows that already have valid `(0, lon)` or `(lat, 0)` metadata and `location IS NULL`.
  - Rationale: Avoids duplicating spatial columns, preserves zero-downtime rollout, and ensures both existing upgraded devices and newly written devices on the equator or prime meridian receive a populated PostGIS `location` point and appear in `near:` spatial queries.
- Decision: Use the same WGS84 point from `platform.ocsf_devices.location` and the same [device geographic fields](specs/device-inventory/spec.md#requirement-device-geographic-coordinates-projection-and-pin-precedence) across Ash, HTTP and SRQL. The [SRQL projection](specs/srql/spec.md#requirement-device-geographic-fields-and-postgis-proximity-filtering) also exposes `has_location`.
  - Rationale: Keeps the spatial point and scalar coordinate fields consistent across every API, SRQL, and UI consumer.
- Decision: Manual operator coordinates set `metadata["location_source"] = "manual"` (and `location_pinned = true`), which sync ingestors MUST NOT overwrite unless an operator explicitly clears the pin.
  - Rationale: Prevents IPAM site centroids from clobbering exact rack/POP pin placements set by operators on the map.
- Decision: API-first design with `GET`/`PATCH`/`DELETE /api/v1/devices/:uid/location` backed by a shared `ServiceRadar.Inventory.DeviceLocation` service and registered in `NarrowScopes`.
  - Rationale: Ensures LiveView, mobile, CLI, MCP, and external automation share identical validation, RBAC, and audit trails.
- Decision: NetMap renders as a signed `@carverauto/serviceradar-dashboard-sdk` package consuming supported SRQL frames (`in:devices`, `in:interfaces`, `in:timeseries_metrics` / `in:snmp_metrics` / `in:gnmi_metrics`) plus canonical live topology edge telemetry and the bounded historical snapshot replay endpoint (`GET /api/v1/topology/replay`).
  - Rationale: Proves operators can extend or customize NetMap views using the public Dashboard SDK and supported query contracts without forking `web-ng`.

## Risks / Trade-offs
- Null Island `(0, 0)` coordinates from misconfigured IPAM sites vs legitimate equator/prime-meridian pins -> Align `platform.sync_device_location()` trigger migration and API/sync validation to reject only `(0, 0)` and out-of-range lat `[-90, 90]` / lon `[-180, 180]`, while accepting `(0, lon)` and `(lat, 0)`.
- Large fleets with thousands of devices at identical site coordinates -> NetMap clusters/aggregates site nodes with drilldown cards showing site health, aggregate CPU/memory, and member device list.
- Historical replay storage growth -> Store compacted periodic topology + link-utilization snapshots on bounded retention with downsampled intervals matching existing telemetry retention tiers.

## Migration Plan
1. Migrate `platform.sync_device_location()` to reject only `(0, 0)` with a one-time backfill reconciling pre-existing valid `(0, lon)` / `(lat, 0)` rows whose `location` is `NULL`, and expose Ash/SRQL/API `location` + coordinate + `location_pinned` fields and `near:` filter (backwards compatible, nullable).
2. Wire `MapboxLocationPicker` + manual inputs in Device Details UI.
3. Ship NetBox & Armis site coordinate extraction in plugin/sync updates.
4. Add topology replay snapshot storage/API and publish the `backbone-netmap` Dashboard SDK package.

## Context
ServiceRadar already enables PostGIS 3.6.2 in CNPG and maintains `platform.ocsf_devices.location` (`geography(Point, 4326)`) via trigger `device_location_sync` (`20261006090001_add_device_location_geography.exs`) whenever `metadata->>'latitude'` and `metadata->>'longitude'` are valid non-zero WGS84 coordinates. The web frontend already bundles `mapbox-gl`, `@deck.gl/*`, `MapboxSettings`, and `MapboxLocationPicker.js`. However, coordinates are currently write-only at the database layer (populated only by the Starlink plugin) and invisible to operators, SRQL queries, API consumers, and dashboard packages.

## Goals / Non-Goals
- Goals:
  - Make device geo coordinates first-class across Ash, CNPG/PostGIS, SRQL, REST API, Device Details UI, and IPAM sync sources.
  - Preserve operator manual coordinate overrides when IPAM sync runs, while allowing automatic coordinate sync when not manually pinned.
  - Enable an Observium-parity geographic Backbone NetMap built cleanly on `@carverauto/serviceradar-dashboard-sdk` with utilization/error overlays and historical replay.
- Non-Goals:
  - Replacing Topology God View's non-geographic force/hierarchical atlas layout; NetMap complements God View as a geographic backbone view and SDK dashboard package.
  - Building a new custom map tile server (reuse existing `MapboxSettings` and token-free fallback basemap).

## Decisions
- Decision: Keep `platform.ocsf_devices.location` (`geography(Point, 4326)`) + GiST index as the single PostGIS spatial column, synced from canonical `latitude`/`longitude` metadata and explicit `location_source` (`manual | netbox | armis | infoblox | starlink | snmp`).
  - Rationale: Avoids duplicating spatial columns while preserving existing `device_location_sync` trigger compatibility and zero-downtime rollout.
- Decision: Manual operator coordinates set `metadata["location_source"] = "manual"` (and `location_pinned = true`), which sync ingestors MUST NOT overwrite unless an operator explicitly clears the pin.
  - Rationale: Prevents IPAM site centroids from clobbering exact rack/POP pin placements set by operators on the map.
- Decision: API-first design with `GET/PATCH /api/v1/devices/:uid/location` backed by a shared `ServiceRadar.Inventory.DeviceLocation` service and registered in `NarrowScopes`.
  - Rationale: Ensures LiveView, mobile, CLI, MCP, and external automation share identical validation, RBAC, and audit trails.
- Decision: NetMap renders as a signed `@carverauto/serviceradar-dashboard-sdk` package consuming SRQL frames (`in:devices`, `in:interface_rates`, topology edge telemetry) plus a bounded historical snapshot replay endpoint.
  - Rationale: Proves operators can extend or customize NetMap views using the public Dashboard SDK without forking `web-ng`.

## Risks / Trade-offs
- Null Island `(0, 0)` coordinates from misconfigured IPAM sites -> Existing trigger and API validation reject `(0, 0)` and out-of-range lat `[-90, 90]` / lon `[-180, 180]`.
- Large fleets with thousands of devices at identical site coordinates -> NetMap clusters/aggregates site nodes with drilldown cards showing site health, aggregate CPU/memory, and member device list.
- Historical replay storage growth -> Store compacted periodic topology + link-utilization snapshots on bounded retention with downsampled intervals matching existing telemetry retention tiers.

## Migration Plan
1. Expose Ash/SRQL/API location fields and `near:` filter (backwards compatible, nullable).
2. Wire `MapboxLocationPicker` + manual inputs in Device Details UI.
3. Ship NetBox & Armis site coordinate extraction in plugin/sync updates.
4. Add topology replay snapshot storage/API and publish the `backbone-netmap` Dashboard SDK package.

## 1. Proof (gates the published format)
- [ ] 1.1 MapLibre Native built into both apps by Bazel; licence notices added.
- [ ] 1.2 The map of design D8 on both phones; record the result there.

## 2. Format and server
- [ ] 2.1 Move `Definition` and `PanelConfig` to `serviceradar_core`; no behaviour change.
- [ ] 2.2 `mobile_view` in the manifest and `PackageImport`: frames, map panels, links, limits.
- [ ] 2.3 `native` flag, definition, panel data and Arrow layer data for packages; OpenAPI and the `mobile` scope allowlist.
- [ ] 2.4 Instance settings as variable defaults, without credentials or upstream addresses.
- [ ] 2.5 Tests: private and shared instances, disabled packages, a viewer without permission for one frame, a stale panel ID, Arrow and its JSON fallback, every import path refusing a bad view.

## 3. SDK and CLI
- [ ] 3.1 `./mobile` export: `defineMobileView` and the panel, layer, colour, sheet and link helpers, with types.
- [ ] 3.2 `mobile` in `dashboard.config` (an object, a module or an exported JSON file), the JSON schema, and `--no-mobile-view`.
- [ ] 3.3 Phone preview in `dashboard dev` with the package's sample frames, light and dark.
- [ ] 3.4 A map template with a mobile view, and an author guide that says how to move JavaScript calculations to SRQL.
- [ ] 3.5 Release the SDK and CLI after a server release that accepts the key.

## 4. Apps (both platforms)
- [ ] 4.1 Arrow reader in each core: shared synthetic files, property tests, fuzz targets.
- [ ] 4.2 Map panel: layers, clusters, colours, sheet, links, no-basemap state, and a list of the same rows for screen readers.
- [ ] 4.3 Packages in the dashboard screen and as home dashboard, with "Open full dashboard".

## 5. Built-in dashboards
- [ ] 5.1 Service Availability.
- [ ] 5.2 Security Findings, Endpoint Inventory, Network Performance, Web RUM.
- [ ] 5.3 Test the shared figures of both versions against the same sample rows.

## 1. Proof (gates the published format)
- [ ] 1.1 MapLibre Native, the bundled font and the outline map built into both apps by Bazel; licence notices added.
- [ ] 1.2 The map of design D8 on both phones; record the result there.

## 2. Format and server
- [ ] 2.1 Move `Definition` and `PanelConfig` to `serviceradar_core`; no behaviour change.
- [ ] 2.2 `mobile_view` in the manifest and `PackageImport`: frames, `where`, map panels, links, limits; the same-version check compares the manifest.
- [ ] 2.3 Layer rows through the JSON path, number conversion, Arrow encoding, truncation and error codes; short-lived frame cache.
- [ ] 2.4 `native` flag, definition, panel data and Arrow layer data for packages; OpenAPI and the `mobile` scope allowlist.
- [ ] 2.5 Instance settings as variable defaults; refusal of secret and upstream names.
- [ ] 2.6 Tile source setting with key and attribution in `platform.mapbox_settings`; the settings page says to use a public key restricted at the provider and that every signed-in user can read it. Tests: the key is absent from `/.well-known/serviceradar/mobile` and every answer without a sign-in, and from logs and audit text.
- [ ] 2.7 Tests: private and shared instances, disabled and revoked packages, a viewer without permission for one frame, a stale panel ID, an `in:wifi_sites` layer, a numeric column stored as decimal, a filtered layer, one row over the limit, the same version with a new view, every import path refusing a bad view.

## 3. SDK and CLI
- [ ] 3.1 `./mobile` export: `defineMobileView` and the panel, layer, colour, sheet and link helpers, with types.
- [ ] 3.2 `mobile` in `dashboard.config` (an object, a module or an exported JSON file), the JSON schema, and `--no-mobile-view`.
- [ ] 3.3 Phone preview in `dashboard dev`: a deck.gl renderer for the map format and simple renderers for the other panels, sample frames, light and dark, reload when the view changes.
- [ ] 3.4 A map template with a mobile view, and an author guide that says how to move JavaScript calculations to SRQL.
- [ ] 3.5 Administrator documentation for the tile source: use a public key restricted at the provider, never a secret key, and every signed-in user can read it.
- [ ] 3.6 Release the SDK and CLI after a server release that accepts the key.

## 4. Apps (both platforms)
- [ ] 4.1 Arrow reader in each core: shared synthetic files, property tests, fuzz targets.
- [ ] 4.2 Map panel: layers, arcs, clusters, colours, sheet, links, outline map or tiles with attribution, and a list of the same rows for screen readers.
- [ ] 4.3 Packages in the dashboard screen and as home dashboard, with "Open full dashboard".

## 5. Built-in dashboards
- [ ] 5.1 Service Availability.
- [ ] 5.2 Security Findings, Endpoint Inventory, Network Performance, Web RUM.
- [ ] 5.3 Test the shared figures of both versions against the same sample rows.

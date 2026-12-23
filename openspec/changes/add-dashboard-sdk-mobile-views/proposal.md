# Change: Mobile views in the dashboard SDK

## Why

Dashboards built with the dashboard SDK are React or WASM programs that draw
themselves in a browser. The mobile apps cannot run them natively, so the approved
plan opens them in the phone's browser. Many of them are the dashboards people care
about most: maps with thousands of points, fed by Arrow frames.

An author should be able to ship a phone version with the package, and it should
look like the rest of the app.

## What Changes

- **SDK:** `defineMobileView()` describes a phone version as data: panels, maps,
  filters and what a tap does. It is part of the package beside the web renderer.
- **Maps:** a `map` panel with points, labels, lines, arcs, clusters, colour rules and
  a detail sheet, drawn by a native map in both apps.
- **Arrow:** a panel can use any of the package's data frames, including Arrow ones.
  Map layers travel to the phone as Arrow; charts and tables are resolved on the server.
- **CLI:** validation with precise errors, and a phone preview in `dashboard dev`.
- **Background map:** country outlines in the apps, or a tile source the administrator sets.
  Its key is a public, provider-restricted key stored in `platform.mapbox_settings` and sent
  only to signed-in users; this one value is an approved exception to the credential rule.
- **Server:** checks the view at import and serves it through the mobile dashboard API.
- **Built-in dashboards** get mobile views, Service Availability first.
- A package without a mobile view still opens in the browser.

## Impact

- Affected specs: `dashboard-sdk`, `mobile-observability`.
- Affected code: the repository `carverauto/serviceradar-sdk-dashboard`, `js/cli`,
  `elixir/serviceradar_core` (manifest), `elixir/web-ng` (definition, mobile API,
  built-in packages) and the `mobile/` apps.
- The stored manifest is already a JSON map. The tile source is a new setting in `platform.mapbox_settings` and needs a migration.
- Existing packages keep working. Their authors have to add a mobile view to get one.
- Depends on: `add-mobile-oauth-and-api`, `add-mobile-dashboards-and-observability`.
  Archive those first; this change modifies a requirement they add.

---
id: dashboard-sdk
title: Dashboard SDK
sidebar_label: Dashboard SDK
description: React-first SDK for browser-module dashboards loaded by ServiceRadar web-ng. Canonical reference lives on the developer portal.
---

# Dashboard SDK

`@carverauto/serviceradar-dashboard-sdk` is the customer-facing surface for
building browser-module dashboards that ServiceRadar imports, verifies, and renders.
Dashboards ship from a customer repository as a signed `renderer.js` artifact
plus a manifest; ServiceRadar handles the host shell, SRQL execution, frame
transport, theme, navigation, and Mapbox/deck.gl injection.

## Canonical reference

The canonical Dashboard SDK reference — including the React hook surface
(`useDashboardQueryState`, `useFrameRows`, `useFilterState`, `useIndexedRows`,
`useMapboxMap`, `useDeckMap`, `useDeckLayers`, `useMapPopup`), composed map
patterns, the Arrow IPC and SRQL primitives, the WASM render-model path, and
the local harness — lives on the ServiceRadar developer portal:

[**Dashboard SDK on developer.serviceradar.cloud**](https://developer.serviceradar.cloud/docs/v2/dashboard-sdk)

The developer portal is the source of truth for SDK documentation. This page
exists so that operators reading the main ServiceRadar docs can discover where
dashboards are authored. SDK usage examples, hook signatures, and pattern
guidance update on the developer portal as the SDK evolves; the main docs
focus on operating ServiceRadar deployments rather than building plugins
against them.

Custom dashboard packages that provide SRQL editing or query-building UI should
fetch `GET /api/srql/catalog` from the host ServiceRadar deployment for entity,
field, control-token, and operator metadata. Treat that catalog JSON as the
canonical client-side reference rather than shipping a separate SRQL field map
inside the package.

## Updating dashboard packages

In **Settings -> Dashboard Packages**, increase the manifest's `version` before
importing a changed renderer or manifest from GitHub or uploading it manually.
The new version starts staged and the enabled version stays active. ServiceRadar
rejects changes to an enabled, revoked, or verified version. Imports and uploads
are marked verified even while staged, and disabling a package keeps that status.

Re-importing the same renderer and manifest (ignoring the manifest's `source`)
returns the stored package. A new GitHub commit alone does not refresh the
recorded commit, ref, signature, or import time. If the package already records
a renderer object key, retrying the import leaves that object untouched and
cannot restore a deleted object.

## Stats frames and row paging

`in:composite_results stats:count() as n by check,verdict` is a GROUP BY, not
a truncated row dump. Do not page it, and do not treat a short result as a
ceiling. Vantage rollups use `by input_key, input_value` (optional
`input_stale`), which unnests `inputs` server-side.

Row frames that can exceed the host page size should call `api.srql.page`
(SDK 0.2.0: `useDashboardFramePagination`) with the signed cursor from
`frame.pagination`. Do **not** put `cursor:` in the query string. Device
labels for a paged results frame come from `in:devices uid:(…)` with at most
200 uids, matching the SRQL IN-list cap.

The host, examples, and React hook contract live on the
[developer portal Dashboard SDK page](https://developer.serviceradar.cloud/docs/v2/dashboard-sdk).

## Map tiles

The iOS and Android apps draw maps for dashboard packages that have a mobile
view, and the web UI uses a token-free fallback basemap for dashboard package
maps when **Enable Mapbox maps** (with a valid Mapbox public token) is not
active. Without a tile source, both draw bundled country outlines behind the
data. To layer raster map tiles over those outlines, open
**Settings -> Network Services -> Integrations -> Mapbox** and fill in
**Map tiles for the mobile apps**:

| Field | Value |
| --- | --- |
| Light address | An `https` address of raster tiles with `{z}`, `{x}` and `{y}`, such as `https://tiles.example.com/light/{z}/{x}/{y}.png`. Other placeholders, such as `{s}` and `{r}`, are not supported. |
| Dark address | Optional. Without it, maps use the light address in dark mode too. |
| Attribution | One line of plain text, shown on every map. It is required, and the tile provider's terms decide what it says. |

Phones and browsers load the tiles straight from this address, not through
ServiceRadar. For signed-in web users, ServiceRadar automatically adds the
validated `https://host[:port]` tile origin(s) to the browser
`Content-Security-Policy` `img-src` directive. Because clients load tiles
directly, the address must be reachable from phones and browsers, and any key
in it is visible to every signed-in user. Use a key that is limited to this
purpose. Settings backups leave out query parameters that look like keys or
tokens, so enter the addresses again after a restore. A key in the path of an
address stays in the backup.

The setting does not depend on **Enable Mapbox maps**. When Mapbox is enabled
with a valid public token, web dashboard maps use the configured Mapbox GL
styles instead of the fallback basemap.

## Related ServiceRadar Docs

- [SRQL Reference](./srql-language-reference.md) — the query language that
  dashboards use to drive their data frames.
- [Wasm Plugins](./wasm-plugins.md) — the WASM extension surface used by
  dashboard render-model packages.

## Where to author dashboards

The [ServiceRadar developer portal](https://developer.serviceradar.cloud) is the
source of truth for the Dashboard SDK, including installation, the React hook
surface, and pattern guidance.

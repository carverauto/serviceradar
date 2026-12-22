## Context

- React packages build deck.gl or Mapbox GL layers in code. WASM packages emit a
  declarative `deck_map` model that the web host draws: scatterplot, text, line and arc
  layers with clusters, colour maps, zoom ranges and popups.
- Authored dashboards are data: a query, a panel type, bindings and a layout per panel.
  `Dashboards.Definition` validates and exports them.
- An Arrow frame is the SRQL result written as an Arrow file with one record batch and
  only Boolean, Int64, Float64 and UTF-8 columns. If a query cannot give Arrow, the
  server falls back to JSON rows.

## Decisions

### D1. A mobile view is data

No package code runs on the phone. The manifest gets an optional `mobile_view`: the
authored dashboard definition format, plus the additions in D2 to D4. An exported
authored dashboard is therefore already a valid mobile view. In the SDK:

    defineMobileView({
      variables: [{name: "region", label: "Region", type: "string", options: ["east", "west"]}],
      panels: [
        stat("Sites down", {frame: "site_totals", value: "down_count"}),
        map("Sites", {
          layers: [points("sites", {
            frame: "sites",
            position: ["longitude", "latitude"],
            color: byValue("status", {up: "ok", down: "critical"}),
            radius: byNumber("ap_count", {min: 5, max: 24}),
            cluster: {untilZoom: 6, sum: ["ap_count", "down_count"]},
            sheet: {title: "name", fields: ["ap_count", "down_count"], link: device("device_uid")},
          })],
        }),
      ],
    })

The helpers return plain JSON, so a WASM author can write the same JSON by hand.

### D2. Panels can use package frames

A panel names a `frame` or has its own `srql_query`. A frame brings its query, limit and
encoding, so web and mobile show the same data. The query runs once for all panels
that share it.

### D3. The map panel

It uses the field names of the `deck_map` model, so the web host's renderer can draw it
too and the SDK preview needs no second one. Differences: colours are status names or
light and dark pairs instead of fixed RGB, and a popup is a bottom sheet with a link.

| Supported | Not supported |
| --- | --- |
| points, labels, lines, arcs, clusters, sums per cluster | polygons, images, floor plans, icons, animation |
| colour by value, size by number, zoom ranges | colour or size computed in JavaScript |
| fit to data, tap for a sheet, link to a device, alert or dashboard | custom popups, drag, drawing |

Anything computed in JavaScript today has to come from SRQL. If several packages miss
the same thing, it is added to SRQL or to this format.

Limits: 24 panels, 6 layers per map, 20,000 points per layer. More rows are reported as
truncated, never dropped silently.

Both apps use MapLibre Native, which gives them the same styling and clustering and
needs no account or key. The basemap is the raster map the web UI uses when no Mapbox
token is set. Mapbox styles need Mapbox's own SDK and are not used. Without internet
access the points appear on a plain background. Before release, confirm that the tile
provider's terms cover use in an app.

### D4. Arrow on the phone

Map layers are requested as Arrow and may arrive as JSON when the server falls back.
Each core gets a small reader for exactly the file described above; any other type is a
clear error. FieldSurvey's vendored Arrow library is not reused, because it is large, is
Swift only, and the readers must be alike. Both read untrusted bytes, so both are fuzzed
and share one set of synthetic Arrow files written by the server's encoder.

For all other panels the server reads the frame and sends the finished values, as it
does for authored dashboards.

### D5. Validation in one place

`Definition` and `PanelConfig` move from `web-ng` to `serviceradar_core`, so every import
path checks the view. The JSON schema the CLI uses is tested against the same valid and
invalid examples. Frames, variables and fields named in a view must exist; fields can
only be checked when the frame declares them.

### D6. API

List entries of type `package` get `native: true`. The definition and panel data endpoints
accept `package/<slug>` beside `authored/<id>`. A map answers with its layers and one data
URL per layer. A panel's ID is derived from its content, so an old ID after a package
update is 404 and the app reloads instead of showing the wrong data.

Access is the same as for the package in the web UI. Queries come only from the installed
manifest and run as the viewer. A variable named like an instance setting starts with that
setting's value; no setting that holds a credential or an upstream address is sent.

### D7. Older servers

Servers reject manifest keys they do not know, so a package with a mobile view needs a
server with this change. `dashboard build --no-mobile-view` builds one without it.

### D8. Prove the map first

Before the SDK format is published: a synthetic map of 20,000 points in one Arrow frame,
clustered, in both apps, built by Bazel, on one older supported iPhone and one mid-range
Android phone. It must pan smoothly. If not, the limits in D3 are lowered.

## Alternatives considered

- **Show the web dashboard inside the app.** Every existing package would work, maps and
  Arrow included, with no work for authors. It needs a restricted web session in the app
  and stays a web page on a small screen. It does not exclude this change and could
  replace the browser as the fallback later.
- **Translate React code automatically.** Not possible: layers are built by arbitrary code.
- **Run package code natively (React Native).** deck.gl and Mapbox GL JS need a browser, so
  packages would be rewritten anyway, and third-party code would run in the app.
- **Panels only, no maps.** Leaves out what many packages are for.

## Cost

- A map engine in both apps, two Arrow readers and a format to keep compatible.
- Authors describe the phone version separately. For a map with a few totals that is about
  as long as the example above.
- Smallest useful part: tasks 1 to 4 with maps, then built-in dashboards one at a time.

## Risks / Trade-offs

- Web and mobile versions can drift. Shared frames reduce that, and the built-in dashboards
  get a test over the same sample rows.

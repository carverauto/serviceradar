## Context

- React packages build deck.gl or Mapbox GL layers in code. WASM packages emit a
  declarative `deck_map` model that the web host draws: scatterplot, text, line and arc
  layers with clusters, colour maps, zoom ranges and popups.
- Authored dashboards are data: a query, a panel type, bindings and a layout per panel.
  `Dashboards.Definition` validates and exports them.
- An Arrow frame is the SRQL result as an Arrow file with one record batch and only Boolean,
  Int64, Float64 and UTF-8 columns. The server can write this format but not read it. Its
  Arrow path also skips steps the JSON path has: unwrapping single-object results such as
  `in:wifi_sites`, the frame's `fields`, and row aliases.
- The web host draws `deck_map` only for JSON frames, 10,000 rows and RGB colours, and the CLI's
  dev harness has no renderer for it.

## Decisions

### D1. A mobile view is data

No package code runs on the phone. The manifest gets an optional `mobile_view` in the authored
dashboard definition format, plus the additions in D2 and D3, which are accepted only there. In
the SDK:

    defineMobileView({
      variables: {region: {label: "Region", type: "string", options: ["east", "west"]}},
      panels: [
        stat("Sites down", {frame: "site_totals", value: "down_count"}),
        map("Sites", {layers: [scatter("sites", {
          frame: "sites",
          where: {region: "$region"},
          position: ["longitude", "latitude"],
          color: byValue("status", {up: "ok", down: "critical"}),
          radius: byNumber("ap_count", {min: 5, max: 24}),
          cluster: {disableAtZoom: 7, sum: ["ap_count", "down_count"]},
          sheet: {title: "name", fields: ["ap_count", "down_count"], link: device("device_uid")},
        })]}),
      ],
    })

The helpers return JSON, which a WASM author can write by hand. The layer above becomes:

    {"id": "sites", "type": "scatterplot", "frame": "sites", "where": {"region": "$region"},
     "position": ["longitude", "latitude"],
     "fill_color_field": "status", "fill_color_map": {"up": "ok", "down": "critical"},
     "radius_field": "ap_count", "radius_min": 5, "radius_max": 24,
     "cluster": {"disable_at_zoom": 7, "aggregate_fields": ["ap_count", "down_count"]},
     "sheet": {"title_field": "name", "fields": ["ap_count", "down_count"],
               "link": {"type": "device", "field": "device_uid"}}}

Slug, title and version come from the manifest. Phones place panels in order, so layout may be
missing or irregular; the lenient rules catalog transfer already uses apply. Any exported
authored dashboard within the limits is therefore a valid mobile view.

### D2. Panels can use package frames

A panel names a `frame` or has its own `srql_query`. A frame brings its query, limit and fields, so
web and mobile show the same data.

`where` adds filters to a frame's query. A value may be a variable, inserted by the typed
substitution authored dashboards use; an empty variable adds no filter. The app's time range
applies to frames too. The web version keeps using the frame unchanged.

The server keeps a frame's rows for a few seconds per viewer, instance, package version, filters
and time range, so panels that load together run one query.

### D3. The map panel

| Supported | Not supported |
| --- | --- |
| points, labels, lines, clusters, sums per cluster | polygons, images, floor plans, icons, animation |
| arcs, drawn as curved lines in one colour | arcs that change colour |
| colour by value, size by number, zoom ranges | colour or size computed in JavaScript |
| fit to data, tap for a sheet, link to a device, alert or dashboard | custom popups, drag, drawing |

Names follow `deck_map` where the meaning is the same. Colours are status names or light and dark
pairs instead of RGB. Anything computed in JavaScript today has to come from SRQL. If several
packages miss the same thing, it is added to SRQL or to this format.

Limits: 24 panels, 6 layers per map, 20,000 points per layer. A frame used by a map must declare its
`limit`, because the default is 500. The server asks for one row more than the limit, so the app
knows when points are missing and says so.

Both apps use MapLibre Native, which needs no key, runs on our minimum versions and draws points,
lines, labels and clusters. Two things it does not provide: arcs, whose curve each core computes
and tests against shared points, and Latin text without font files, so both apps bundle one openly
licensed font for labels and cluster counts.

**Background map.** The tiles the web UI falls back to without a Mapbox token are no longer free of
a key: the provider now answers with an "API KEY REQUIRED" picture and status 200. So:

- the apps contain country and region outlines from public-domain data. This is the default. It
  needs no key, account or internet access;
- an administrator can configure a tile source: address, key and attribution. The server sends
  it with the map, the phone loads tiles directly from that source, and the attribution is
  always visible. Many providers forbid relaying tiles through a server.

Mapbox styles need Mapbox's own SDK and are not used. The web fallback is a separate bug.

**The tile key.** The key of the tile source is part of the tile address. It is stored in
`platform.mapbox_settings`, not encrypted, and sent to signed-in phones, because phones load tiles
directly from the provider. This is an approved exception to the rule that integration credentials
live in `platform.network_credential_secrets`, for this one value only. The credential store does
not fit: a value that every signed-in user can read is not a secret. The conditions:

- the settings page and the documentation tell administrators to use a public key that is
  restricted at the provider, and that every signed-in user can read it. A secret key must not
  be put there;
- the key is never in the public discovery document (`/.well-known/serviceradar/mobile`) or in
  any other answer given without a sign-in;
- the key is never written to logs or to the audit text.

### D4. Arrow on the phone

The server runs every frame through its JSON path, which unwraps, projects and pages the rows, and
encodes map layers as Arrow at the end. A layer is thus the same whichever encoding the web version
asked for. Fields used as position, size or sum are converted to numbers first, because the
database returns some numbers as text; rows that cannot be converted are left out and counted.
For all other panels the server sends finished values, as for authored dashboards.

Each core gets a small reader for exactly the file described above; any other type is a clear
error. FieldSurvey's vendored Arrow library is not reused, because it is large, is Swift only, and
the readers must be alike. Both read untrusted bytes, so both are fuzzed and share one set of
synthetic Arrow files written by the server's encoder.

### D5. Validation in one place

`Definition` and `PanelConfig` move from `web-ng` to `serviceradar_core`, so every import
path checks the view. The JSON schema the CLI uses is tested against the same valid and
invalid examples. Frames, variables and fields named in a view must exist; fields can
only be checked when the frame declares them.

### D6. API

List entries of type `package` get `native: true`. The definition and panel data endpoints accept
`package/<slug>` beside `authored/<id>`. A map answers with its layers and one data URL per layer. A
layer that fails answers with the usual error object and the other layers still draw. A panel's
ID is derived from its content and position, so an old ID after a package update is 404 and the
app reloads instead of showing the wrong data.

Access is the same as for the package in the web UI, and the package must also be enabled and
verified. The web page relies on the renderer download for that check, and the app downloads no
renderer. Queries come only from the installed manifest and run as the viewer.

A variable named like an instance setting starts with that setting's value. Import refuses a
variable named like the package's credential or base URL setting, including the default names
`api_key_secret_id` and `api_base_url`, or like a setting marked as a secret reference or password.

### D7. Versions

Servers reject manifest keys they do not know, so a package with a mobile view needs a server with
this change. `dashboard build --no-mobile-view` builds one without it.

Publishing the same version again is treated as "nothing changed" when the renderer file is the
same. That would silently ignore a new mobile view, so the manifest is compared too, and a changed
one needs a new version number.

### D8. Prove the map first

Before the SDK format is published: a synthetic map of 20,000 points in one Arrow frame,
clustered and with labels, in both apps, built by Bazel, on one older supported iPhone and one mid-range
Android phone, in airplane mode too. It must pan smoothly, and the server must deliver the frame
within its ten-second frame timeout. If not, the limits in D3 are lowered. Android uses the MapLibre
package that falls back to OpenGL on phones without Vulkan.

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

- A map engine, an outline map and a font in both apps, two Arrow readers, preview renderers in the
  CLI, and a format to keep compatible.
- Installations that want street-level background maps need their own tile provider account.
- Authors describe the phone version separately. For a map with a few totals that is about
  as long as the example above.
- Smallest useful part: tasks 1 to 4 with maps, then built-in dashboards one at a time.

## Risks / Trade-offs

- Web and mobile versions can drift. Shared frames reduce that, and the built-in dashboards
  get a test over the same sample rows.

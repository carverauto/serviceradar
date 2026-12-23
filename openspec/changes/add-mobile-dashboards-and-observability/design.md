## Context

Authored dashboards have eleven panel types: table, stat, count, gauge,
availability, line, area, bar, category, status list and pivot. Camera grids are
added by the camera wall work and rendered by `add-mobile-cameras`. Dashboard
packages are React/WASM bundles that run in the web host.

## Decisions

### D1. Folders behave as on the web

The app requests one folder level at a time and shows breadcrumbs. A template is
listed in every descendant folder and opens with that folder's variables. The
app holds the folder it was opened from as part of the location, so links,
recents and back navigation return to the same template at the same folder.
Favourites are the ones the user already keeps on the server, so they match the
web.
Folder editing, moves, grants and import stay on the web.

### D2. Phone layout is derived, not authored

Panels flow in one column in layout order (row, then column); two adjacent stat
panels share a row. Tablets use the authored grid. No second layout is stored.

### D3. Native charts

Swift Charts on iOS. On Android, a small set of Compose canvas charts, since the
panel set is limited and fixed. The server returns bounded series, so the app
does not downsample.

### D4. Dashboard packages open in the browser

They need the web host's WASM and React runtime. The catalog lists them, marked
as web dashboards, and opens them in the system browser. Embedding a web view
would need cookie sessions inside the app, which the sign-in design avoids.

### D5. SRQL is the read path

Lists are SRQL queries with server paging. Filter chips and the editor edit the
same query, so the user can always see and copy it. Refresh happens on pull and
on a visible interval while a screen is open. Live log tailing over a socket is
left out until polling proves insufficient.

## Risks / Trade-offs

- Wide tables read poorly on a phone. Tables show the first columns as a list
  and the full row on tap.
- PR #7594 is open and may change; the app depends on the JSON API, not on it.

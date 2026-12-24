---
id: self-authored-dashboards
title: Self-Authored Dashboards
sidebar_label: Self-Authored Dashboards
description: Build ServiceRadar dashboards directly in the web UI from SRQL source queries and guided visualizations.
---

# Self-Authored Dashboards

Self-authored dashboards let operators build dashboards inside the ServiceRadar
web UI without writing a dashboard package. Each dashboard is driven by one or
more SRQL source queries. Each source query can produce one or more compatible
outputs, and those outputs become panels on the dashboard canvas.

Use self-authored dashboards when you want to assemble fleet, site, service,
availability, trend, or troubleshooting views from data already searchable with
SRQL. Use the [Dashboard SDK](./dashboard-sdk.md) when you need to ship a custom
React dashboard package with bespoke rendering code.

## Finding dashboards

Open **Dashboards** from the sidebar. Browse one folder at a time and use the
breadcrumbs to go back. If someone shares a dashboard with you and you cannot
see its folder, look under **All dashboards** at the root.

From the library you can:

- search across folders, authored dashboards and dashboard packages, or filter
  with SRQL such as `in:dashboards type:package status:active`. Results are
  paged and show only the parts of each path you can see.
- open a dashboard by its generated seven-digit ID or optional slug;
- mark dashboards as favorites;
- choose **Set as default** on a dashboard to make it your
  [sign-in homepage](./auth-configuration.md#default-homepage-after-sign-in);
- import a report from a first-party release, a GitHub repository, or an uploaded
  definition file (requires create and edit dashboard permissions).

Dashboard slugs must start with a letter and may contain lowercase letters,
numbers, and dashes. Pure seven-digit slugs are rejected because those route
segments are reserved for generated dashboard IDs.

## Organizing the catalog

Choose **New folder** at the root or inside another folder. Use **Move to
folder** on a folder, authored dashboard or package instance. You need edit
access to the item and the destination folder. Existing dashboard links keep
working after a move. Use **Move up** and **Move down** to reorder sibling
folders. Before deleting a folder, move out all children, including archived
dashboards.

### Folder variables and templates

Under **Edit folder**, enter one `name=value` per line in **Variables**.
For example, set `site=west` on a parent and `site=annex` on a child.
An authored dashboard in the child uses `annex` by default. A viewer's choice
wins over the nearest visible folder value. A valid folder value overrides
the dashboard default and joins any restricted list of options. If the
nearest value is invalid for an integer, number or boolean variable, the
dashboard uses its own default without checking more distant folders.

A name defined only on a folder becomes a string variable. Panel queries
refer to a variable as `$site` or `${site}`. A value with surrounding spaces
or a line break is shown as a quoted JSON string, such as `note="  two\nlines"`.

To reuse an authored dashboard, open **Folder template** in its editor.
Select a descendant folder and choose **Preview** before choosing **Make
folder template**. The preview lists each panel query, including trend
queries, as it runs there with its row count. Changing a panel discards the
preview. Open the dashboard under **Folder templates** in a
descendant to use that folder's variables. Edits apply everywhere because
each folder opens the same dashboard. Package instances do not use folder
variables or templates.

### Transferring a folder tree

Open a folder and choose **Export** to download JSON. The export follows
visible folders and includes folder variables, template flags and the draft
or active authored dashboards you can open that have panels. It skips package
instances and access grants. An export is limited to 8 MiB, the most an
import accepts; for a larger folder the export is refused, so export its
subfolders separately.

At the destination folder or root, choose **Import**, select the JSON file
(up to 8 MiB) and choose **Import here**. New folders keep the visibility
recorded in the file. **New dashboards are shared**, even if they were
private when exported. Check the destination's [folder grants](#sharing-and-access)
first.
Import matches folders by slug under each parent and dashboards by slug
across the catalog. It keeps existing matches, even empty dashboards, and
adds missing items under matching folders. A failed import leaves the
destination unchanged, so you can fix the file and retry it. Look for newly
imported dashboards under **Reports** in their folders.

## Creating a dashboard

Start from **Analytics** or the dashboard library and choose to create a new
dashboard. A new dashboard starts with only dashboard metadata:

- title;
- optional description;
- optional slug.

Save the dashboard before adding panels. This gives the dashboard a stable
route, owner, generated dashboard ID, and permission boundary before panels are
created.

## Query-first authoring

Dashboard panels are created from source queries. The intended flow is:

1. Open **Dashboard Creator** or **Settings** on a dashboard you can edit.
2. Add a source query with a label and SRQL query.
3. Run the query.
4. Inspect the sample rows and detected fields.
5. Choose a compatible output.
6. Add the output to the canvas.
7. Drag, resize, compact, and save the dashboard layout.

The builder uses the returned schema to guide visualization choices. For
example, a table-shaped query can become a table, but it should not offer an
availability gauge unless the output has fields that can map cleanly to
available and total values. This keeps dashboard creation from becoming a
guess-and-check loop.

## Source query examples

List recent service checks:

```srql
in:services time:last_1h sort:timestamp:desc limit:25
```

Count devices by type:

```srql
in:devices stats:count() as total by type sort:total:desc
```

Build an availability rollup:

```srql
in:devices stats:count() as total, count_if(is_available) as available by type
```

Create a time bucket for trend panels:

```srql
in:services time:last_7d bucket:1h stats:count() as total, count_if(status:"ok") as ok by bucket
```

Use the [SRQL Cookbook](./srql-cookbook.md) and
[SRQL Reference](./srql-language-reference.md) for entity names, filters,
aggregations, and bucket syntax.

Dashboard authoring clients should use `GET /api/srql/catalog` as the canonical
SRQL catalog for entity, field, control-token, and operator completions. Avoid
copying SRQL field lists into browser code or dashboard packages; the catalog
keeps authoring hints aligned with the server-side SRQL surface.

## Visualization types

The dashboard builder can offer visualizations based on query output shape:

- **Table** for row-oriented data.
- **Stat / count** for single-value metrics.
- **Gauge / availability** for ratio outputs such as available versus total.
- **Bar and line charts** for grouped or bucketed numeric data.
- **Pivot tables** for grouped summaries where users need to compare dimensions.
- **Camera grids** for `in:cameras` queries.

Panel forms should present field selectors and display options rather than raw
JSON. If a visualization requires a field such as a numerator, denominator,
label, timestamp, or metric value, the builder should offer compatible fields
from the source query output.

### Automatic refresh

Set **Refresh interval seconds** in the panel editor to reload a panel by itself:
5 to 86400 seconds, or 0 for no refresh. Panels saved earlier with 1 to 4
seconds reload every 5 seconds.

- The next interval starts when the last reload has finished, so a slow query is
  never run twice at once.
- The first reload comes a little early (by up to half the interval, at most 30
  seconds), so that panels do not all reload together.
- Nothing reloads while the browser tab is hidden. When you return, panels whose
  time has passed reload one after another.
- If a reload fails, the panel keeps its last rows and shows the error.
- A panel does not reload while you edit it.

Your access is checked at every reload. If you may no longer open the dashboard,
you are taken off it; if you may no longer run a panel's query, its rows are
cleared.

A camera grid has no refresh interval, because it keeps itself up to date (see
below).

### Camera grids

A camera grid shows pages of live camera tiles, so a dashboard that has one is a
camera wall. Its query selects the cameras, for example
`in:cameras group:$site`, and must not contain `stats:`. Choose **Camera Grid**
after previewing the query, then set:

- **Tiles per page**: 1, 2, 4, 8, 9, 16, 25, 32, 36, 49 or 64.
- **Offline cameras**: whether they keep a tile or are left out.
- **Tour interval**: 10 to 3600 seconds, or empty for no tour. A tour shows the
  next page after each interval and starts over after the last page. With no
  tour, the same page is read again every 60 seconds.
- **Pinned cameras**: up to 200, shown first in your order, even when the query
  does not select them, and not repeated on a later page.

Each viewer sees only the cameras they may view, pinned ones included. Every tile
shows the camera's latest still. Only tiles in view play live video, and a tile
stops 30 seconds after it leaves the view or the browser tab is hidden. A camera
without live video keeps its tile and shows the reason. A tile whose relay ended
or was refused for a passing reason keeps its last picture (or still) and
retries automatically (and at once when its agent reconnects). **Refresh** in
the panel menu reads the current page again and retries cameras in view that are
waiting to reconnect; cameras that are playing keep playing, and cameras with
permanent credential or setup failures are retried only when they return to
view.

## Layout

Dashboards use a grid canvas. Editors can drag and resize panels, compact the
layout after removing panels, and save the layout with the dashboard. Operators
should avoid leaving single panels stranded in half-width rows unless that is an
intentional layout choice.

## Sharing and access

Open a folder's **Access** panel to grant a user or group view or edit access.
Folder grants apply to the folder and descend through non-private folders.
They add to direct grants on shared authored dashboards and shared package
instances. A private folder blocks inheritance, and grants on that folder
have no effect.

Only the owner and users with the corresponding `view_all` permission can
open a private authored dashboard or package instance. Neither direct nor
inherited grants give access while the dashboard is private. Review existing
grants before switching back: direct grants apply again under Shared or
Public, and grants inherited from a folder apply again only under Shared.

Revoking a grant takes effect on the next request. Other grants still apply.

Dashboard access is permission-aware:

| Visibility | Who can open it |
| --- | --- |
| Private | The owner, and users with `analytics.dashboards.view_all`. |
| Shared | The same people, plus the users and groups it is shared with. |
| Public | Everyone with analytics access. |

The owner can edit a private dashboard and its panels. Other users need both
`analytics.dashboards.view_all` and `analytics.dashboards.edit`. Anyone who
can open a private dashboard also needs `analytics.dashboards.delete` to
archive or delete it, including the owner.

Owners and editors with `analytics.dashboards.share` can change visibility under
**Settings > Sharing**. Granting a user or group access to a private dashboard
changes it to Shared. Removing the last grant leaves it Shared.

Selecting Private warns you if the dashboard has grants. Saving keeps those
grants but suspends both view and edit access through them. Sharing again
reactivates **all** retained grants, even if you add just one new recipient.

Scheduled emails continue while a dashboard is private. Remove any schedule
whose recipients should no longer receive the report.

Earlier versions let the people a private dashboard was shared with keep opening
it. The upgrade changes those dashboards to Shared, so nobody loses access.
Private dashboards without grants stay private. After conversion, users with
a view grant and `analytics.reports.schedule` can schedule reports without
edit access.

Use groups for reusable access boundaries. Groups are not dashboard-specific;
other ServiceRadar features can use the same user groups over time.

## Reports and email delivery

Reports are authored SRQL dashboards, not a separate sidebar product. The
dashboard library has a **Reports** section for reports shipped with ServiceRadar
(such as **New devices**, `in:devices first_seen:last_30d`) and for reports
imported from a first-party release, a GitHub repository, or an uploaded
definition. Device pages also show **Added** next to Last Seen.

Use **Import report** in the dashboard library to add a report from one of the
three sources. Import is idempotent: a slug that already exists is kept as-is
and you are told it was kept.

Dashboards can be emailed on a schedule when outbound mail is configured under
**Settings -> Mail**. See [Outbound Mail](./outbound-mail.md) for adapters
(Local vs Test vs SMTP) and the SMTP field-by-field setup. Owners can schedule
their own dashboards. Users with the report-schedule permission can also
subscribe to public or shared reports.

Creating or changing a dashboard or schedule is recorded in AshPaperTrail and
shows up in Settings -> Audit -> History.

Report delivery is asynchronous. A scheduled dashboard report should not block
interactive dashboard viewing or editing.

A report that could not be sent at its time, for example during an outage, is sent
once when ServiceRadar runs again. If more than six hours have passed, it is left out
and the next report follows at the next regular time.

## Operational notes

- Keep SRQL source queries focused. Prefer multiple clear source queries over
  one query that tries to drive unrelated panels.
- Use labels and panel titles that describe the operational question, such as
  "ZZA workstation availability" or "Hypervisor service failures".
- Prefer bucketed queries for trend-over-time panels.
- Use pivot tables when the operator needs to compare multiple dimensions
  without exporting data.
- Use the Dashboard SDK only when the built-in panel types cannot express the
  desired visualization.

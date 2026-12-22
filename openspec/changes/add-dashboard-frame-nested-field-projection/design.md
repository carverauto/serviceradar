# Design: Nested keys in dashboard frame fields

## Context

`FrameRunner` runs each declared frame through SRQL, auto-paginating row frames
in pages of `@max_page_size` rows, then projects each row to the frame's
`fields` (`project_result/2`). Projection matches top-level keys only, string
first and then an existing atom; anything else is dropped.

`content_hash` is computed over the projected `results`, and
`DashboardFrameChannel` dedupes refresh pushes by hashing the frames without
their volatile freshness stamps. Both therefore move whenever any projected
value moves.

For `in:devices`, SRQL selects the full device row, including about a dozen
JSONB columns, regardless of `fields`.

## Goals / Non-Goals

- Goals: let a frame carry only the nested keys it uses, and let change
  detection ignore keys it did not ask for.
- Non-Goals: column pushdown into SRQL SQL; a larger page size; keyset paging;
  a frame cache shared across viewers.

## Decisions

### D1. Dotted paths project at their own nesting

`"metadata.site"` produces `%{"metadata" => %{"site" => value}}`, not a flat
`"metadata.site"` key. A renderer written against the whole column keeps
working when its manifest narrows to the keys it reads, and several paths under
one parent merge into one map.

Alternatives: a flat dotted key (the plugin input builder's shape) would force
every renderer to change how it reads a field when its manifest narrows.

### D2. Exact keys first; unresolved paths are omitted

An exact top-level key always wins, so no existing frame changes output, and a
column whose name contains a dot is still projected whole. A path is split on
`.` only when no top-level key matches. Each segment is looked up as a string
key, then an existing atom, the same rule top-level fields already use. A path
through a missing key, a non-map value or a struct is omitted, the same as an
unknown top-level field, and leaves no empty parent behind.

When both a whole column and one of its paths are declared, the result is the
whole column in either order: a path merges into the column already projected,
and a later whole column replaces a partial one.

### D3. Change detection follows projection, with no extra code

`content_hash` and the channel dedupe already hash the projected rows, so
narrowing `fields` is enough for a frame to stop changing when only unrequested
keys change. Nothing else is touched.

### D4. Why not push the projection into SQL now

The largest remaining cost is that SRQL reads and decodes every column of every
device row, about a dozen of them JSONB, before projection discards most of it.
Narrowing the SQL select list means a dynamic projection in the SRQL device
query and a typed row model that tolerates absent columns. That is a larger
change with its own compatibility surface. This change gives the frame contract
the vocabulary (`metadata.<key>`) such a pushdown would need, without
committing to it.

### D5. Why not a larger page size

Total SQL and decode work is proportional to rows times columns, not pages, so
fewer, larger pages save only the per-page round trips.
`add-composite-results-stats-and-frame-paging` deliberately keeps row-frame
pages modest, and nothing here argues otherwise.

## Risks / Trade-offs

- A package that declares dotted fields against an older host receives rows
  without those keys. Mitigation: the omission is silent and consistent, so a
  renderer can treat the field as absent. Package authors should state the
  minimum host version.
- Arrow IPC frames are not projected today, and still are not.

## Migration Plan

None. Existing manifests project exactly as before.

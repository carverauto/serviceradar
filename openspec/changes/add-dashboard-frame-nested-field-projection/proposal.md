# Change: Project nested keys in dashboard frame fields

## Why

A dashboard frame's `fields` list can name only top-level row columns. A fleet
dashboard that needs two or three keys out of a device's `metadata` must
therefore declare the whole `metadata` column, and every row carries the full
blob: integration bookkeeping, provenance, sync identifiers and sweep state the
renderer never reads.

That costs twice, for every viewer:

1. **Payload.** The frame is JSON-encoded and pushed with every unused key, so a
   frame of a few thousand devices is several times larger than the data the
   renderer uses.
2. **Change detection never settles.** The frame's `content_hash` and the
   channel's dedupe hash are computed over the projected rows. Some `metadata`
   keys (sweep counters and timestamps) are rewritten on every sweep, so a frame
   that carries the whole column almost never hashes the same twice. The
   15-second refresh then re-pushes the full frame instead of a heartbeat, and
   the browser re-decodes and re-renders rows whose visible values did not
   change.

## What Changes

- A frame `fields` entry MAY be a dotted path into a map-valued column, such as
  `metadata.site` or `switch_port_attachment.switch_hostname`.
- The host projects the value at the same nesting
  (`%{"metadata" => %{"site" => ...}}`), so a renderer reads `row.metadata.site`
  whether it declared the whole column or one key of it.
- An exact top-level key is still matched first, so existing frames project
  exactly as before. A path that does not resolve is omitted, the same as an
  unknown top-level field today. A whole column declared alongside one of its
  paths wins.
- `content_hash`, and the channel dedupe built on the same rows, now ignore
  changes to keys a frame did not ask for.

## Impact

- Affected specs: `dashboard-sdk` (frame field projection).
- Affected code: `elixir/web-ng/lib/serviceradar_web_ng/dashboards/frame_runner.ex`
  (`project_result/2`) and its unit tests.
- No manifest, SRQL or SDK change: `fields` already accepts any string, and an
  older host silently drops a dotted entry it cannot resolve. A package that
  relies on dotted fields therefore needs a host that includes this change.
- Not in scope: reducing the columns SQL reads. SRQL still selects every device
  column, and projection still happens after the fetch. See `design.md`.

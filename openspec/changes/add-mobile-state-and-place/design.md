## Context

The steps come from section 8 of the phone design. Code was read at staging `b1e7e94c41`.
The apps, `contracts/mobile/` and the mobile routes are on branches that are not merged.
Nothing was built, run or measured. Load figures are arithmetic.

## Goals / Non-Goals

- Goals: no hidden emergency; a resolved alert that can be read; a known speed of Home; a
  place for a fault.
- Non-Goals: a second read path beside SRQL; a cache before a measurement asks for it;
  anything under "Not now" in the proposal.

## Decisions

### D1. `sort:severity:desc` means worst first

The rank is 4 emergency, 3 critical, 2 warning, 1 info, 0 anything else.

- A sort without a direction means `desc`, so the plain `sort:severity` gives the answer
  people expect. `in:events sort:severity_id:desc` is also worst first.
- Both apps send `asc` today and change one word. An app that sends `desc` to a server
  without step 1 gets warnings first. An app that still sends `asc` to a server with step
  1 gets info first. Neither pair should reach users: the mobile routes are not on
  staging yet, and the tasks put step 1 before them and the app change into the app
  branch. A test build of today against a server with step 1 is affected.
- Alternative: `asc` as worst first. No change in the query of the apps, and safe for
  every pair of versions, but the plain `sort:severity` would show info first for good.
- The apps need a second change in any case. Both map emergency and critical to one level
  and put the oldest first, and the red band has room for three alerts.

### D2. Retention counts from the end

The condition becomes `triggered_at < cutoff AND COALESCE(resolved_at, triggered_at) <
cutoff`. The first part keeps the index on `triggered_at` usable. A suppressed alert has
no `resolved_at` and keeps today's rule.

### D3. The list Resolved has no time filter

`time:` on alerts compares the time raised. With `time:last_7d` an alert raised 10 days
ago and resolved now is missing, whatever the order is. The cleanup already limits the
list, and the app loads it in pages. SRQL sets no default time for alerts.

- The query is `in:alerts status:resolved sort:resolved_at:desc,triggered_at:desc,id:desc`.
  A server without step 2 skips `resolved_at` and still sorts by `triggered_at`.
  `resolved_at` has whole seconds, and many alerts can be resolved at once, so `id` is
  needed for a fixed order between pages.
- The list with filters under Explore keeps its query in `contracts/mobile/queries.json`.
  There the user sees and changes the time range, and it means the time raised. The link
  "All" of the calm Alerts page opens the segment Resolved, not that list. The apps can
  no longer show the new text as filter chips; the page Resolved has none.

### D4. Measure before sharing answers

The limit, for the load of task 3.1 on the default 3 web nodes:

- 95 of 100 rounds of Home are complete within 2 seconds.
- No request fails or runs into a time limit.
- A device list on the web takes at most twice as long as without the load.

The numbers are a proposal. The owner can change them before the run, not after it.

If the limit is missed, the slowest query is looked at first. If the number of equal
queries is the cause, the follow-up is that phones share one recent answer per web node.
What is known for it:

- The mobile server branch has a cache with one run per key, `Dashboards.FrameCache`. The
  follow-up extends it and does not add a second one. Today it keeps errors for its keep
  time, and when it is full every waiting caller runs the query.
- Timer and pull need separate limits. An answer at most 15 seconds old means up to 4 runs
  a minute per query and node; 2 seconds on a pull means up to 30.
- Only `devices` and `alerts` would be shared, after the permission check of each caller.
  Cameras are limited per user.

### D5. Neighbours come from Postgres

Atlas writes its map to `topology_world_relations`, indexed by both ends of a link. The
route reads the rows of the active layout version with `active = true` from there and
joins `ocsf_devices` for name and state. A link that disappears from the map is set
`active = false`, not deleted, so a read without that filter returns it as a neighbour
and cannot use the two endpoint indexes, which cover only active rows. It needs no graph
database read and none of the web's map tiles.

- **Links that count.** The table also holds links to external networks and tunnels, and
  the name of a link alone does not say how sure it is. The rows are checked in this
  order, the same as `RelationRow::topology_class/1` of Atlas, and the first that matches
  decides:

  | Order | Rows | Shown as |
  | --- | --- | --- |
  | 1 | evidence `external` or `external-egress`, any kind | left out |
  | 2 | `EGRESSES_TO`, `BORDER_HANDOFF` or `EXTERNAL_EGRESS` | left out |
  | 3 | evidence `inferred` or `inferred-segment`, any kind | probable |
  | 4 | `ATTACHED_TO` | attached |
  | 5 | `HOSTED_ON` | hosted |
  | 6 | `INFERRED_TO` | probable |
  | 7 | evidence `direct` or `direct-physical` | cable |
  | 8 | evidence `logical` or `direct-logical`, such as tunnels | left out |
  | 9 | evidence `endpoint-attachment` | attached |
  | 10 | evidence `hosted` or `hosted-virtual` | hosted |
  | 11 | anything else | left out |

  Probable links stay in, because ports learned from the address table of a switch are
  among them. The app marks them.
- **One entry for each neighbour.** Several links to it are a list in that entry, at most
  8. The limit of 64 and the total count neighbours. An entry with a sure link is never
  marked as probable.
- **Neighbour without a live device row** (deleted, or never in the inventory): left out
  and not counted, because nothing can be opened.
- **Order:** offline, unknown, online, then by name.
- **Rights and switch** are the same as for the web map: `devices.view`,
  `analytics.view`, and Atlas turned on. Bootstrap reports the feature `atlas`.
- **Time:** `map_changed_at` is when the map last changed. A rebuild that finds nothing new
  writes nothing, so an old time can mean a quiet network or a job that has stopped. The
  app writes "Map changed 14 min ago", never "checked". Every link has its own last time.
- **What goes away.** Evidence of cable links that is not confirmed is deleted after three
  times the slowest discovery interval, at least 180 minutes by default. Attached, hosted
  and inferred links are kept and marked stale. The app says "Connected to it", never
  "behind it" or "cause".
- **Without a route:** `in:device_graph` gives current `CONNECTS_TO` peers with their
  device ID, and a second query their state. `in:devices
  switch_port_attachment.switch_hostname:"switch01.example.com"` gives attached devices
  where that field is filled: from one kind of inventory integration, a configuration
  plugin, or a fact recorded through the API. Links that only discovery found do not
  fill it. That is why the route is recommended, as the last step.

## Already covered by other changes

| Need of the design | Change |
| --- | --- |
| Acknowledge, snooze and resolve | `add-mobile-dashboards-and-observability`, task 1.1 |
| Counts by severity and status | `add-srql-alerts-stats` |
| Push with Acknowledge and Snooze | `add-mobile-push-notifications` |
| Stills, live view and recordings of one camera | `add-mobile-cameras` |
| Account for the app store review | `add-mobile-app-foundation`, task 5.5 |

## Risks / Trade-offs

- Saved queries that sort alerts by severity change their order -> named in the proposal
  and in the SRQL reference.
- With a long retention time the list and count of resolved alerts grow -> the list has
  pages; the count is timed in step 3.
- The sites on Home depend on tags that people set -> documented; without tags the place is
  left out, never guessed.
- The map can be old -> the route sends the time of its last change and of each link.

## Migration Plan

No migration. Steps 2 to 4 can be reverted alone. In step 1, server and apps go back
together, because the direction would be wrong otherwise.

## What was read

Staging:
- Severity as text, default order and `id` rule: `rust/srql/src/query/alerts.rs:269-335`;
  `time:` as time raised: `:117-120`; tests that fix the `id` rule:
  `rust/srql/src/query/tests/entity_examples.rs:1584-1613`.
- No default time for alerts: `rust/srql/src/query/plan.rs:220-252`.
- No direction means `desc`: `rust/srql/src/parser/order.rs:16-24`,
  `docs/docs/srql-language-reference.md:166`.
- Severity values `elixir/serviceradar_core/lib/serviceradar/monitoring/alert.ex:558`;
  `resolved_at` in whole seconds `:645`.
- Cleanup: `elixir/serviceradar_core/lib/serviceradar/jobs/alerts_retention_worker.ex:22-34`;
  schedule `jobs/core_crontab.ex:85`; default `elixir/serviceradar_core_elx/config/runtime.exs:1320`.
- Web nodes and pool: `helm/serviceradar/values.yaml:1558`, `:1573`.
- Map tables: `elixir/serviceradar_core/lib/serviceradar/network_discovery/world_relation.ex:20-35`,
  `:108-122`; no write when nothing changed `world_worker.ex:206-226`; time of the change
  `world.ex:487-492`, `world_head.ex`.
- Link kinds: `elixir/serviceradar_core/native/topology_atlas_nif/src/model.rs:118-139`;
  external networks `:989-1069`; learned ports `:947-954`; last time in the digest `:1647`.
- Pruning: `rust/dgraph-topology/src/client.rs:759-787`,
  `network_discovery/topology_graph/pruning.ex:10-22`, `topology_graph/utils.ex:8-9`, `:113-128`;
  the map keeps its cable links when all evidence is gone: `canonical_rebuild.ex:23-31`.
- `in:device_graph`: `rust/dgraph-topology/src/reads.rs:37-41`, `:109-193`.
- Switch port of a device: filter `rust/srql/src/query/devices/filters.rs:213-223`; row
  `rust/srql/src/models/inventory.rs`; index `baseline/platform_schema.sql:26160`; sources
  `elixir/serviceradar_core/lib/serviceradar/inventory/source_facts.ex:304-361`,
  `go/cmd/wasm-plugins/opentext-nom/attached_switch_port.go:105`.
- Prefix Tags use `site` for flows: `docs/docs/prefix-tags.md:7`.

App branch:
- Queries: `contracts/mobile/state_queries.json`, `contracts/mobile/queries.json:9`,
  `mobile/android/explore/src/state/StateQueries.kt:27-32`,
  `mobile/ios/explore/Sources/State/StateQueries.swift:49-50`.
- One level and oldest first: `mobile/android/explore/src/Marks.kt:27`,
  `state/InstallationState.kt:105-107`, `state/AlertsOverview.kt:29`, `:41`,
  `state/HomeSentence.kt:20`; `mobile/ios/explore/Sources/State/StateRows.swift:12-18`,
  `InstallationState.swift:122-129`, `AlertsOverview.swift:25`, `:51`, `HomeField.swift:164-166`.
- List Resolved: `mobile/android/appmodel/src/screens/AlertsScreen.kt:49-53`,
  `mobile/ios/appmodel/Sources/State/AlertsScreen.swift:12-18`; link "All":
  `mobile/android/app/src/state/AlertsContent.kt:170`, `mobile/ios/app/Sources/Alerts/AlertsView.swift:80`.

Mobile server branch:
- `elixir/web-ng/lib/serviceradar_web_ng/dashboards/frame_cache.ex:41-61`, `:101-107`;
  allowlist `elixir/web-ng/lib/serviceradar_web_ng_web/auth/narrow_scopes.ex:117-130`.

## Not checked

- Speed of any query, and the size of an outage in which Home becomes slow.
- How many installations tag their devices with a site, or fill the switch port.
- Saved dashboards and queries in databases that sort alerts by severity.
- `in:device_graph` with the token of a phone. The allowlist opens `POST /api/query`; no
  request was sent.
- The JSON:API route for alerts, which may have the same text order. The apps do not use it.
- An unknown first sort field turns off the default order of `in:alerts`. That is a
  separate small defect; no query of the phone depends on it after step 2.

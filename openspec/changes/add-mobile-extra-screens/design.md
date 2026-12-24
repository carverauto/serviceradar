## Context

The ideas come from the approved phone design and from tasks 5.3 to 5.7 of
`add-mobile-state-and-place`. Server code was read at staging `4c79ba60f1`, the apps at
`1994a502bf` (`feat/mobile-shift`) and, for devices and ports, at `1f8c8d6333`
(`feat/mobile-shift-2`), which is newer and contains the first. Nothing was built, run or
measured.

## Goals / Non-Goals

- Goals: more use of data that is already recorded; never a number that looks complete
  and is not.
- Non-Goals: a second read path beside SRQL; panels that only the phone has; a longer
  history in Postgres.

## Decisions

### D1. Goals for the speed, written down before measuring

The data, all invented, on an installation with 3 web nodes, once with StarRocks and once
without:

- 10,000 devices with 260,000 changes of state in 90 days, which is two a week for each
  device. One device has 600 changes. One day has 2,000 outages. Without StarRocks only
  the last 14 days are written, because older ones are deleted there.
- 6 hours of reply times for all devices, one a minute.
- 500 ports with 4 counters, one value a minute, for 24 hours.
- 20,000 alerts in 3 days.

The goals for every query of steps 1 to 5, for each page of a paged answer:

- Alone, 95 of 100 answers arrive within 1 second.
- Beside the outage load of Home, 95 of 100 arrive within 2 seconds, and Home keeps its
  own limit (`add-mobile-state-and-place`, design D4). Without that load script, only the
  first line counts.
- No request fails or runs into a time limit, and no answer is larger than 1 MB.

The paged cases are measured page by page and as a whole walk: the device with 600
changes (two pages), and the day with 2,000 outages (four pages) and their devices in
requests of 200. The report gives the time of each page and of the whole walk.

These are goals, not limits for the customer. When one is missed, the cause is looked
for first: the plan, an index, the query text. Leaving the part out is the last choice,
and the owner makes it.

A step must pass on both stores. It is not offered for one store only, because the two
would be hard to explain and to test.

### D2. Availability is counted from the recorded changes

    in:device_availability_history device_uid:"<uid>" time:last_90d sort:changed_at:desc,device_uid:desc,to_state:desc limit:500

- `limit:500` is a page size. The app follows `next_cursor` until it has all changes of
  the 90 days, and draws only then. Both apps decide by `next_cursor`; the iPhone app
  counts rows today.
- Both apps already count the last 7 days this way (`DeviceUptime`, `Uptime`), with the
  words "99.8% online in 7 days" and "98.8% online in the known 3 days". The step changes
  the query, the length and the paging. It keeps the rules: a row says that
  the device was `from_state` from `from_since` until `changed_at`; the device row covers
  the time since `availability_changed_at`; all other time is unknown and does not count;
  the share is cut after one decimal, so a device with an outage never shows 100%.
- `time:last_90d` and not a range of local days: 90 days is the longest range the server
  accepts, and a clock change can make 90 local days one hour longer.
- These cursors count rows and end at `srql_max_cursor_offset`, 100,000 rows by default.
  One device would need a change every 78 seconds for 90 days to reach it.
- A device whose state has not changed for longer than the server keeps changes is still
  known since `availability_changed_at`. So the known time can be longer than 14 days
  without StarRocks. An operator who limits all telemetry in Postgres to fewer days also
  shortens this history.
- An installation that has just been upgraded can still be deciding its first states. The
  web then shows ping history. The phone cannot see that and shows the time as unknown.

### D3. The busiest hour comes from the points of the chart

The port screen already asks for 24 hours in points of 15 minutes. The phone groups them
into hours of its own time zone. An hour counts when it lies wholly between the start and
the end of the 24 hours and has all four points. Four points alone are not enough: from
10:45 on, the running hour has four points too, and so can the first hour, of which only
a part was asked for. In and out are counted apart. The newest hour wins when two are
equal. Without a complete hour, or when the highest is 0, there is no line.

- The answer cannot be cut: 97 points for at most 6 counters are 582 rows, the limit is
  1,200.
- Alternative: a second query with `bucket:1h`. Its hours are UTC hours, so they are wrong
  in time zones with a half hour, and it is one more request.
- Alternative: the hourly rollup. In Postgres its rate is the highest minus the lowest
  counter value, so a counter that starts again at 0 gives a very large false hour. That
  hour would win.

### D4. 24 hour lines only on the green Home

    in:device_availability_history from_state:unavailable time:last_24h sort:changed_at:desc,device_uid:desc,to_state:desc limit:500
    in:devices uid:("<uid>", ...) limit:200

- `limit:500` is a page size. The app follows `next_cursor` until it has the 24 hours. It
  asks for the tags in requests of 200 devices, because the server takes at most 200
  values in a list, as many requests as there are new devices. Until all pages are there,
  Home shows no lines; the rest of Home does not wait.

- A row of the first query is an outage that has ended. A device that is still offline has
  no such row, and Home asks for at most 24 offline devices. On the green Home nothing is
  offline, so the first query is enough. That is the reason for the rule. Home is green
  only for a user who may see devices and alerts.
- The second query gives the tag `site`. The phone keeps the sites it has and asks only
  for new devices.
- Block: from the first to the last moment at which devices of the site were offline
  without a break. Depth: the number of different devices in it. At most 4 sites, those
  with the longest total outage first; all others share the last line "Other sites", with
  their outages on it.
- Both apps have this drawing (`DayLanes`), so far only in the gallery. It gets deeper up
  to about 12 devices and writes number and length beside the largest block of a line. Its
  last line is "4 other sites" and stands for sites without an outage. That has to change:
  the line can have outages, and it has no number, which would need one more request.
- Without a row the drawing is one empty line with "No recorded outage in 24 hours".
- A device without a site, or one that is no longer listed, goes to the last line. If no
  device has a site, there is one line without a name.
- A failed page or tag request leaves all lines out until the next try. The time it
  would cover is never drawn as calm, because a line means "all online".
- Time in which the state was unknown is not drawn, and the caption says "Recorded outages
  in 24 hours".
- Asked again after 5 minutes, or when Home turns green. It never delays the rest of Home.

### D5. One kind of value in the device list

    in:timeseries_metrics metric_type:"icmp" metric_name:"icmp_response_time_ns" device_id:("<uid>", ...) time:last_1h bucket:5m agg:avg series:device_id sort:timestamp:desc limit:1300

- Asked for the online devices of a loaded page, at most 100. For devices without a point,
  a second query asks for `metric_type:"sweep"` and
  `metric_name:"sweep.host.icmp_response_time_ns"`. The two are never mixed in one mean.
  The web asks the same two in the same order, and then an older form that the phone
  leaves out.
- One hour touches at most 13 points for each device, so 1,300 rows cannot be cut.
- The value is the newest point, in milliseconds. The row shows it only when the hour
  holds at least two points whose starts are at most 15 minutes apart, and the newest
  began at most 15 minutes ago. Otherwise the row keeps "Online for ...". 15 minutes are 5
  for the point, 5 between two pings and 5 until the app asks again.
- A sweep runs once an hour by default, so its devices have one point in the hour and
  keep "Online for ...", also just after the sweep, until somebody sets an interval of 15
  minutes or less. Without the second point the row would show a value for 15 minutes
  after each sweep and then lose it for 45.
- The line has gaps by the rule of the chart on the device page: where two points are more
  than 2.5 steps apart.
- The scenario rules in `contracts/mobile/scenarios/README.md` say that a row has no
  measurement because no single request has those of 50 devices. For one kind of value
  this query does. That sentence changes with this step.
- Several values in one answer do not work: `series:` takes one field, and one mean over
  several metrics would mix units.
- The cheaper form is the same text with `time:last_15m`, without a line.
- Needs `observability.metrics.view`. Without it the phone does not ask.

### D6. Alerts are counted by the server

    in:alerts time:last_24h stats:"count() as alerts by time"

This is refused today. `in:mtr_traces` accepts `by time:1h`, and the SRQL spec already
describes it in "Time bucket as a stats group dimension". As there, the column of the time
is called `bucket`. Alerts are in Postgres on every installation.

- **The server picks the step.** It takes the smallest of 1m, 5m, 15m, 1h, 6h and 1d for
  which ceil((end - start) / step) is at most 90, and 1d when none is: 1h for 24 hours, 6h
  for 7 days, 1d for 90 days. Steps begin at UTC multiples of the step, so the first and
  the last step can be cut by the range, and there can be one row more, such as 91.
- **No cursor and no pages.** The step keeps the answer small at every range, so there is
  no highest number of steps, no clamp and no refusal because of size. `limit:` has no
  effect on this form, and the answer carries no `next_cursor` and no `prev_cursor`.
- **Where a cursor is made today.** `translate.rs` (`offset_cursors`) gives every plan
  without keyset an offset cursor and `pagination.limit`; `engine.rs` (`build_pagination`)
  makes one when the rows reach `plan.limit`; `srql.ex` passes the cursor of the
  translation on when the rows reach that limit. With `limit:1` all three would offer a
  next page that repeats the answer. The change: the plan marks this answer as complete,
  and `translate.rs` and `engine.rs` then return no cursor and no `pagination.limit`.
  `srql.ex` only passes on what the translation gives, so it follows without a change.
- **Rows.** Each row has `bucket` (the start of the step), the count under its alias, and
  `step` in seconds, so that a chart can name it. A step without alerts returns 0.
  Without that row, a line chart would draw a straight line from the step before to the
  step after.
- **Every alert once.** One statement resolves the range and reads it once, so start and
  end are the same for every step. Each step holds the alerts from its start up to, but
  not including, the start of the next; the range end itself belongs to the last step. An
  alert exactly on a boundary is counted once, and the sum of all steps equals the count
  of the range.
- `by time:<duration>` stays refused for alerts, as today, with an error that names
  `by time`. A fixed step can be added later when a screen needs it; it would need pages
  over long ranges, and that is why none are built now.
- `time` must be the only group, and the query must have a time range. Both keep the rule
  for 0 simple. One severity is a filter: `severity:critical`.
- The other groups of alerts stay largest first (`add-srql-alerts-stats`).
- It counts alerts by the time they were raised, not alerts that were open in that step.
- Dashboard panels: a line panel binds its time axis as `time_field`.
  `Definition.selects_field?/2` accepts the field `bucket` today only when the query
  contains `by time:`. It must also accept it for bare `by time`, so that
  `time_field: "bucket"` is valid.
- Alternative: 24 count queries, one for each hour. Exact today, but 24 requests on every
  refresh.
- Alternative: count the rows on the phone. It loads every alert of the range, see the
  proposal.

## Risks / Trade-offs

- The lines on Home need the `site` tag, which people set -> one line without it.
- A lost record looks like time without an outage in D4 -> the caption says "recorded".
- D5 adds the most load -> asked every 5 minutes at most, last app step, easy to leave out.

## Migration Plan

None. Every step can be reverted alone. An app with step 5 in a dashboard against an older
server shows the error of that panel, as for any other query.

## What was read

Server:
- History rows, filters and refused clauses: `rust/srql/src/query/device_availability_history.rs`,
  `rust/srql/src/query/starrocks/device_availability_history.rs`; reading rule
  `elixir/serviceradar_core/lib/serviceradar/inventory/availability/history.ex:13-19`; web
  timeline `elixir/web-ng/lib/serviceradar_web_ng_web/live/device_live/availability_data.ex`.
- 90 days as the longest range: `rust/srql/src/query/cagg.rs:96-110`,
  `rust/srql/src/time.rs:101-106`.
- 14 days in Postgres: `elixir/serviceradar_core/lib/serviceradar/observability/data_retention_worker.ex:28-29`;
  365 days in StarRocks: `elixir/serviceradar_core/priv/starrocks/0042_device_availability_transitions.sql`;
  only index `elixir/serviceradar_core/priv/repo/migrations/20261115000000_create_device_availability_transitions.exs`.
- A full page has a cursor: `elixir/web-ng/lib/serviceradar_web_ng/srql.ex:575-583`,
  `rust/srql/src/query/translate.rs:211-266`, `rust/srql/src/query/engine.rs:266-305`. At most
  200 values in a list: `rust/srql/src/parser/filters.rs:6`.
- Rates and buckets: `rust/srql/src/query/downsample/sql.rs`, `rust/srql/src/query/starrocks.rs`;
  hourly rollup `elixir/serviceradar_core/priv/repo/migrations/20260619090000_rebuild_interface_hourly_with_partition.exs:48-54`.
- Reply time on the web: `elixir/web-ng/lib/serviceradar_web_ng_web/live/device_live/icmp_data.ex:11-15`.
- Alert groups: `rust/srql/src/query/alerts.rs:351-420`, their SQL
  `rust/srql/src/query/alerts.rs:459-490`; the model for D6
  `rust/srql/src/query/mtr_traces.rs:1147-1195`; deletion of alerts
  `elixir/serviceradar_core/lib/serviceradar/jobs/alerts_retention_worker.ex:18-34`.
- Panel types: `elixir/web-ng/lib/serviceradar_web_ng/dashboards/authored/visual_options.ex`;
  the field `bucket` of a panel: `elixir/web-ng/lib/serviceradar_web_ng/dashboards/definition.ex:406-410`.
- Permissions: `elixir/web-ng/lib/serviceradar_web_ng/srql/entity_access.ex`.
- No upper limit of rows for `POST /api/query`: `rust/srql/src/config.rs:110`,
  `elixir/serviceradar_srql/native/srql_nif/src/lib.rs:130`.
- A sweep runs once an hour by default:
  `elixir/serviceradar_core/lib/serviceradar/sweep_jobs/sweep_group.ex:332-337`; a check
  once a minute: `elixir/serviceradar_core/lib/serviceradar/monitoring/service_check.ex:301-305`.

Apps:
- The 7 days: `mobile/ios/explore/Sources/Devices/DeviceUptime.swift`,
  `mobile/android/explore/src/device/Uptime.kt`; the texts of all queries of a device in
  `contracts/mobile/page_queries.json`; the rules in `contracts/mobile/scenarios/README.md`.
- Traffic of a port with 1,200 rows, opened with 24 hours:
  `mobile/ios/explore/Sources/DetailQueries.swift`, `mobile/android/explore/src/device/Traffic.kt`,
  `mobile/android/appmodel/src/screens/InterfaceScreen.kt:23`.
- Load of the ports in the last 30 minutes: `mobile/ios/explore/Sources/Devices/DeviceQueries.swift`,
  `DevicePorts.swift`; `mobile/android/explore/src/device/DevicePorts.kt`.
- Row of the device list: `mobile/ios/explore/Sources/Devices/DeviceGroups.swift`.
- Requests and the green Home: `mobile/ios/appmodel/Sources/State/StateBoard.swift`,
  `mobile/ios/explore/Sources/State/HomeField.swift`, `mobile/android/explore/src/state/StateLoader.kt`.
- 24 hour lines: `mobile/ios/ui/Drawing/DayLanes.swift`, `mobile/android/ui/drawing/DayLanes.kt`.

## Not checked

- Speed of every query, on both stores.
- How often devices change state on a real installation, and how many tag a site.
- What the history does with devices that were merged.
- How long a change takes until it is in the history. When Home turns green at once after
  an outage, that outage can be missing until the next request.
- How often installations ping their devices. That decides how many rows step 4 fills.
- Whether a line panel on the web draws the answer of step 5 once `bucket` is accepted
  (task 5.6).
- The CPU panel that the proposal names as the replacement for busy hours.

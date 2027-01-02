---
title: SRQL Reference
---

# SRQL Reference

**SRQL** (ServiceRadar Query Language) is a compact `key:value` language for
querying devices, events, logs, flows, and telemetry. This page is the complete
reference: grammar, queryable entities, filterable fields, operators, time syntax,
and aggregation.

New to SRQL? Start with the [SRQL Tutorial](./srql-tutorial.md) for a guided
walkthrough, or jump to the [SRQL Cookbook](./srql-cookbook.md) for ready-made
recipes.

## Overview

The Rust-based SRQL engine (`rust/srql`) parses the `key:value` syntax into a
query AST and validates the query plan. Web-ng executes SQL plans against the
configured backend and returns consistently shaped results. Agent extension
fleet plans use the scoped read models described in
[Agent extension fleet queries](#agent-extension-fleet-queries).

Use SRQL to:

- Select a data domain with `in:<entity>`.
- Filter with `key:value` pairs, wildcards, lists, ranges, and negation.
- Scope to a time window with `time:`.
- Shape results with `sort:`, `limit:`, and pagination cursors.
- Summarize with `stats:` aggregations or `bucket:` downsampling.

## Query structure

A query is a whitespace-separated list of tokens. Every token is either the `in:`
selector, a reserved keyword (`time`, `sort`, `limit`, `stats`, etc.), or a
`key:value` filter. Tokens may appear in any order, but every query **must** include
exactly one `in:` selector.

```
in:<entity> [key:value ...] [time:<window>] [sort:<field>[:dir]] [limit:<n>] [stats:<expr>]
```

Example:

```srql
in:devices vendor_name:Cisco hostname:%core% time:last_7d sort:last_seen:desc limit:20
```

### Tokenization rules

- Tokens are separated by whitespace.
- Wrap values containing spaces in quotes: `vendor_name:"Axis Communications"`.
  Single quotes, double quotes, and backticks are all accepted.
- Parentheses `( )` and brackets `[ ]` group list and range values; whitespace
  inside them does not split the token.
- Keys are case-insensitive and lowercased before matching.

## The `in:` selector

`in:<entity>` chooses which data domain to query. The entity name is
case-insensitive, and most entities accept several aliases (for example
`in:devices` and `in:device` are equivalent).

See [Queryable entities](#queryable-entities) for the full list of entities,
aliases, and fields.

## Operators

SRQL infers the operator from the value you write.

| Form | Operator | SQL behavior |
|------|----------|--------------|
| `field:value` | equals | `=` |
| `!field:value` | not equals | `<>` |
| `field:%text%` | contains | `ILIKE` (case-insensitive) |
| `!field:%text%` | does not contain | `NOT ILIKE` |
| `field:(a,b,c)` | one of | `IN (...)` |
| `!field:(a,b,c)` | none of | `NOT IN (...)` |
| `field:>n` | greater than | `>` |
| `field:>=n` | greater than or equal | `>=` |
| `field:<n` | less than | `<` |
| `field:<=n` | less than or equal | `<=` |

Notes:

- **Negation** applies to the *key*, written as `!key:value`. Writing `key:!value`
  is not supported.
- **AND** is implicit: listing multiple filters means all of them must match.
- **OR** for a single field is the list form `field:(a,b)`. There is no general
  `OR` keyword across different fields -- parenthesized expressions such as
  `(dst_port:22 OR src_port:22)` are **not** valid SRQL (they tokenize as a
  single broken `key:value`). Cross-field "either side" cases use dedicated
  bidirectional fields instead (see below). Tracking for full boolean groups:
  [issue #3557](https://github.com/carverauto/serviceradar/issues/3557).
- **Bidirectional flow helpers** (flows / attributed_flows):
  - `ip:` / `endpoint_ip:` -- either endpoint IP
  - `port:` / `endpoint_port:` -- either endpoint port
  - `cidr:` -- either endpoint in a CIDR
  - Prefer these over inventing `(src_* OR dst_*)` syntax
- **Ranges** are expressed by repeating a numeric field with two comparison bounds:
  `usage_percent:>80 usage_percent:<95`. For rows with a recorded value, use the
  opposite comparison (`<=`/`>` or `>=`/`<`) to express the complement of an upper
  or lower bound; rows with a missing (`NULL`) value match neither bound. A
  leading `!` on a comparison filter is rejected.
- List filters accept at most 200 values.

## Wildcards

`%` matches any run of characters in fields that support wildcard filtering.
Wildcard matches are case-insensitive. Prefix the field name with `!` to negate
the match.

```srql
in:devices hostname:router-%      # starts with "router-"
in:devices hostname:%.lab          # ends with ".lab"
in:devices hostname:%core%         # contains "core"
```

Quoting a single value preserves spaces but still lets SRQL interpret `%` as
a wildcard and a leading `<` or `>` as a comparison. On fields that support
lists, use a one-item list to match those characters literally. For example,
`in:devices vendor_name:("<unknown>")` matches the vendor name `<unknown>`.

Device breakdown links, **Find similar** in **All Metadata**, and dashboard
links for datastores without a device use this form when needed. Keep the
parentheses when editing these searches. The visual builder leaves lists
such as `("80% full")` and `("<unknown>")` in the text editor so it won't
change their meaning. On the Devices page, **Include deleted** preserves
these lists when you toggle it.

## Time scoping

Use `time:` (alias `timeFrame:`) to constrain time-series queries. If you omit a
time window, the engine applies a default window.

### Relative windows

`time:last_<number><unit>` -- units are `m` (minutes), `h` (hours), `d` (days), and
`y` (years).

```srql
in:events time:last_30m
in:logs time:last_24h
in:flows time:last_7d
```

### Shortcuts

```srql
in:events time:today
in:events time:yesterday
```

### Absolute ranges

Bracket syntax `[start,end]` accepts RFC 3339 timestamps. Leave a side blank for an
open-ended range.

```srql
in:events time:[2026-01-01T00:00:00Z,2026-01-02T00:00:00Z]
in:events time:[2026-01-01T00:00:00Z,]      # open end
in:events time:[,2026-01-02T00:00:00Z]      # open start
```

### Limits

Most queries are capped at a 90-day time range. Aggregated metric queries (a metric
entity combined with `stats:` or `bucket:`) may span 395 days. `in:sweep_coverage`
may span 400 days, the coverage rollup's query ceiling. `in:sweep_results` keeps
the 90-day cap. Hourly rollups serve the aggregates that have a stored column.
`agg:last` does not use them; see
[Downsampling with `bucket`](#downsampling-with-bucket).

## Sorting and pagination

- `sort:<field>[:asc|:desc]` -- orders results. Direction defaults to `desc`.
  Multiple sort keys are comma-separated: `sort:time:desc,bytes_total`.
  `order:` is an accepted alias for `sort:`.
- For `in:device_availability_history`, use
  `sort:changed_at:desc,device_uid:desc,to_state:desc` on CNPG or StarRocks
  to break ties when a device has multiple transitions at the same time.
- Device queries support `sort:hostname:asc` and `sort:hostname:desc`,
  including hostname as a secondary sort key. UID ascending is the final
  tie-breaker. Null hostnames appear last in ascending order and first
  in descending order; empty hostnames remain empty strings.
- `limit:<n>` -- caps the number of rows returned in one page. Must be a
  positive integer. An explicit limit is the limit that runs. When
  `srql_max_limit` is set above zero, that configured maximum still applies.
  Grouped device stats default to 20 groups when `limit:` is omitted. A page
  that comes back full includes `next_cursor`, which means further rows or
  groups may exist.
- On `bucket:` queries `sort:` selects which end of the time window survives
  `limit:`, not the order rows come back in. See
  [Downsampling with `bucket`](#downsampling-with-bucket).
- Pagination is cursor-based. Callers pass `next_cursor` back for the next page,
  and `prev_cursor` back for the previous page when that response has one.
- The configured cursor-offset cap applies to ordinary queries. Seasonal
  `stats:profile_hour_of_week(value)` and `stats:profile_hour_of_week_full(value)`
  queries are exempt so cohort discovery and baseline delivery can page to
  completion. A query may also set `window_scan:true` to take the same
  exemption. Maintenance jobs that have to cover a time window use it.
  Interactive queries omit it and still receive the cursor-limit error past
  the ceiling. This exception applies to both query execution and SQL
  translation, including caller-supplied queries; it is not restricted to
  internal workers. Per-page row limits still apply.
- A `devices` or `agents` query sorted by `uid` alone (`sort:uid:asc` or
  `sort:uid:desc`; repeating the same `sort:uid` token changes nothing), and
  with no `stats:`, `rollup_stats:`, or `bucket:`, is paged by key instead of
  by row offset. The same holds for a `cameras` query sorted by `id` alone
  (`sort:id:asc` or `sort:id:desc`). Without an explicit sort, `in:cameras`
  still orders by display name and then ID, using offset cursors.
  With key-based paging, each new page starts after the previous page's
  last key. The cursor-offset cap does not apply. Key cursors only go forward:
  `prev_cursor` is null, and `direction: "prev"` is rejected. A cursor issued
  for one order is rejected by a query with a different order or entity. An
  offset cursor for the same query is still read at that offset; when that
  page is full, its `next_cursor` is a key cursor. Any other sort, including
  `sort:uid:asc` after another `sort:` key, and any `stats:`, `rollup_stats:`,
  or `bucket:` query, keeps offset cursors. Cursors stay opaque either way.

## Resource context

Log, event and alert details request resource context automatically when
you have `devices.view` and the deployment supports it. Without either,
you can still open records you have permission to read. The context stays
separate from copied or exported source data, rule drafts and stream queries.

In **Current inventory**, **Checked** shows when ServiceRadar looked for a
match. See **Later observations for this device** for historical probe
changes, alerts and anomaly episodes within the displayed intervals. Check
each list for partial results or conflicting reports. On event details,
**Alerts originating from this event** can appear even without a device match.

Add `context:resource` to a scoped Web-NG JSON row query for `logs`, `events`
or `alerts`. Each page requires access to the source and `devices.view`.
The page limit is capped at 20. Source fields, row order and cursors are
preserved at that limit. Aggregations, field selection, streaming and Arrow
output are unsupported.

```srql
in:events context:resource time:last_1h sort:time:desc limit:10
```

In the visual builder, choose **Resource context** under **Context**.
Supported filter edits keep that selection. Switching to an incompatible
source clears it. To edit a query like the one above in the builder, include
one supported sort and an explicit limit. Use one value per filter field.
If a filter edit would lose context, the builder keeps the previous draft.
Use the text editor for queries the builder cannot preserve, including
filters with leading or trailing spaces in the value.

MCP clients can call `get_srql_catalog` with `entity` set to the source.
If the entity advertises `resource_context`, include its `token` in the
query passed to `execute_srql`. The catalog omits this option when the
caller lacks either required permission.

Each row includes a version 1 `resource_context`. Check `resolution` before
using `subject.uid`. A `resolved` row identifies one device UID in
active inventory at `checked_at`. Its availability, when present, describes
current state. It can differ from the state at `source_at`. For `unresolved`,
`ambiguous`, `stale` or `incomplete` rows, inspect `reason`.

For Proxmox guest CPU, memory and disk pressure events, `collection_target.uid`
identifies the device queried by the plugin. SRQL verifies the VM or container
against current inventory on that host (`host_guest`) or its cluster
(`cluster_guest`). `resident_host.uid` identifies the current host. A migration
can make it different from the collector. The binding describes the time of
the check and makes no claim about earlier placement.

The event must declare the Proxmox inventory plugin as its source and the
declaration must match the producer recorded by the platform. When
that producer is a plugin assignment, SRQL confirms its plugin, agent and
partition with one read of those assignments per page, which requires `plugins.view`.
Without that permission, SRQL skips the read and these guests stay unresolved with
`reason: unsupported_reference`. Other references need no plugin access.

The guest number must be unique within the host or cluster, and the guest
type must match the event.
An offline host must have no assigned guests. If the guest lacks a device UID,
SRQL returns `unresolved` with `reason: no_match` and retains the verified
`collection_target`.

For resolved rows, the JSON API and MCP `execute_srql` report the earliest
UTC timestamp used for the match in `resource_context.identity_observed_at`.
The optional `resource_context.identity_observations` object shows the inputs.
A direct match includes only `subject_last_seen_at`, the device's last contact.
For a guest, that field records the guest device's last contact and the
object also includes the following times.

- `collection_target_last_seen_at` records the collector device's last contact.
- `host_inventory_at` records the standalone host observation or the earliest
  observation across the original host lookup and all verified cluster members,
  even if the member list has a newer observation for the original host.
- `guest_inventory_at` records the guest inventory observation even when
  runtime is unknown.

Host and guest inventory observations must be at most five minutes old.
Older device contact times can make the summary older. Contact times are
independent of `subject.observed_at`, which dates the availability change.

Rows without a resolved subject omit the breakdown. Older servers also
omit it on resolved rows. Treat missing times as unknown. Do not infer
them from the summary or availability.

`subject.available` comes only from the guest device. When inventory reports
a known state, `subject.runtime` and `subject.runtime_observed_at` describe it
independently of availability. A stopped guest can have unknown availability.

Guest references never fall back to the collector. When an alert's grouping
metadata identifies a guest, SRQL leaves the subject unresolved with
`reason: unsupported_reference` and skips the linked event lookup.

For an alert with no device UID, SRQL can follow its exact `event_id` once
with events access. The lookup covers the 24 hours ending at `checked_at`
rounded down to the second, regardless of the alert query's time range.

For an event, `resource_context.source_links.alerts` can contain up to three
alerts triggered by that event, newest first, even when no device resolves.
Check `coverage` before treating empty `items` as evidence of no matches.
Without alerts access, the link family is omitted.

For resolved rows, `resource_context.evidence` reports later observations
on the exact subject UID. Each authorized family has its own `coverage`,
`reasons` and up to three newest `items`. The window excludes `from_exclusive`
and includes `through` (`checked_at`). It starts at the source time or one
hour before the check, whichever is later.

- `transitions` lists active probe changes by `changed_at`. Its composite
  ID joins the device UID, UTC time and destination state with slashes.
  A reachability change alone cannot establish service impact.
- `alerts` uses `triggered_at`. For event rows it excludes alerts triggered
  by the source event. Empty results say nothing about older open alerts.
- `anomaly_episodes` uses `episode_uid` as the ID and `last_seen_at` as the time.

These references carry `correlation: current_identity` for the inventory match.
Only an empty list with `complete` coverage means no matches in that window.
Clipping, conflicting transitions and result limits make coverage `partial`.
The 200-candidate limit applies per family across the page. If the combined
contexts exceed 64 KiB, SRQL trims references and marks affected lists
`partial` with `byte_limit`, preserving subject identity.

Missing or future source times make all authorized evidence families
`unavailable`. A read error or timeout affects only the family whose read
failed, though all reads share the page deadline. An omitted family gives
no information about whether matching records exist.

## Aggregation with `stats`

`stats:` collapses rows into summary values.

```
stats:<function>(<field>) as <alias> [by <field>]
```

- Functions: `count`, `sum`, `avg`, `min`, `max`.
- `count()` takes no field; the others require one.
- `as <alias>` names the result column.
- `by <field>` groups results (the SQL `GROUP BY`).
- Combine multiple aggregations with commas:
  `stats:"count() as total, avg(value) as average"`.

```srql
in:devices stats:count() as total by type
in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_24h stats:avg(value) as avg_cpu by metric_name
in:flows time:last_1h stats:sum(bytes_total) as bytes by src_ip sort:bytes:desc
```

Legacy `in:cpu`, `in:memory`, `in:disk`, and `in:processes`
(with canonical names `cpu_metrics`, `memory_metrics`, `disk_metrics`, and
`process_metrics`) remain supported. They project the corresponding
`sysmon.*` samples in `timeseries_metrics` into legacy row fields on both CNPG
and StarRocks through Readers. Saved filters, stats, sorting, and downsampling
keep working.

Historical aggregates use existing timeseries hourly rollups when those rollups
preserve the requested fields, filters and series. The general rollup retains
device identity and metric values; CNPG's disk rollup also retains mount points.
Charts use hourly rollups only for buckets that are positive multiples of one
hour. Sub-hour and nonintegral-hour buckets use retained raw samples at the
requested resolution. Rollup-compatible aggregates include the full hours
containing the start and end timestamps, with the same effective window when
a stale warehouse rollup triggers a raw retry. Averages are weighted by sample
count. Shapes that require byte tags, host identity, process
names or other unretained dimensions read only the configured raw retention
(seven days by default on CNPG). StarRocks mount-specific queries also use raw
retention because its general hourly rollup does not retain mounts. This
compatibility does not restore expired samples or guarantee full historical
equivalence, and it never reads the retired dedicated sysmon tables.

New metric envelopes persist `resource.host_id` as `tags.host_id`, which supplies
legacy host fields, filters, series and sorting on both backends. Previously
stored samples without that tag do not acquire host identity retroactively.

### Composite-result stats

`in:composite_results` now honours `stats:`. The previous ignore dumped
matching rows, so a query that looked like a rollup still hit the
2,000-row frame ceiling. Unsupported aggregations and group fields
return `InvalidRequest` instead of that silent dump.

Only `count()` is supported. Group fields: `check` (aliases
`check_slug`, `slug`), `check_name`, `verdict`, `status`, `input_key`,
`input_value`, `input_stale`. `input_*` fields unnest the `inputs`
JSONB map with `jsonb_each` so a vantage rollup is a GROUP BY, not a
client fold. Default limit 100 when `limit:` is omitted. An explicit
`limit:` is honored. A full page sets `next_cursor`. Unquoted stats tokens
cannot contain spaces; write `by check,verdict` or quote the
expression.

```srql
in:composite_results stats:count() as n by check,verdict
in:composite_results check:pci-isolation stats:count() as n by verdict
in:composite_results check:pci-isolation stats:"count() as n by input_key, input_value, input_stale"
```

Do not group on `hostname`. Hostname is a second `in:devices uid:(...)`
frame scoped to the current page of result uids.

### Grouping devices by a tag or metadata key

`in:devices` can group on a JSONB sub-key as well as a column, which is how you
chart a dimension that only exists as a tag:

```srql
in:devices stats:count() as total by tags.gate limit:100
in:devices tags.site:ZZA stats:count() as total by tags.gate limit:100
in:devices stats:count() as total by metadata.integration_type
```

Devices missing the key are counted under `Unknown` rather than dropped. The
grouped result names the column with its full path (`tags.gate`), which is also
what `sort:` expects: `sort:tags.gate:asc`.

Groupable device fields: `type`, `vendor_name`, `risk_level`, `availability`,
`is_available`, `is_active`, `gateway_id`, `network`, `availability_changed_at`
(5-minute UTC bucket; alias `availability_changed_at_5m`), `tags.<key>`,
`metadata.<key>`.

SRQL uses only the first comma-separated address in the device's `ip` field
for network grouping, CIDR filters, and range filters. The `network` field
groups IPv4 addresses by `/24` and IPv6 addresses by `/64`. If the first
address is missing or invalid, the device appears under `Unknown` and does
not match CIDR or range filters.

Grouped queries return at most **100** rows and default to **20**, so set
`limit:` explicitly when a dimension has more distinct values than that --
otherwise the chart silently shows a subset.

## Downsampling with `bucket`

For time-series charts, `bucket:` groups rows into fixed time buckets.

- `bucket:<duration>` -- bucket width using `s|m|h|d` suffixes (e.g. `bucket:5m`).
- `agg:<function>` -- bucket aggregation: `avg` (default), `min`, `max`, `sum`,
  `count`, `rate` (per-second rate of change for counters), `rate_sum` (per-second
  rates summed across the series collapsed into a bucket), or `last` (alias
  `latest`: the value of the newest sample in the bucket, for gauges such as a
  position or a battery level). `agg:last` reads raw samples on CNPG and on
  StarRocks. Hourly rollups have no newest-sample column, so this aggregate is
  never served from them.
- `series:<field>` -- splits buckets into one series per distinct value.
- `value_field:<field>` -- which numeric field to aggregate.

```srql
in:timeseries_metrics time:last_7d bucket:5m agg:avg series:metric_name
in:flows time:last_1h bucket:5m agg:sum value_field:bytes_total
in:timeseries_metrics metric_name:drone.position.lat time:last_2m bucket:2m agg:last series:tags.asset_id
```

Buckets are always **returned** oldest-first, because that is what a chart renders.
`sort:` instead chooses which end of the window `limit:` keeps when the range holds
more buckets than the limit allows:

- `sort:time:desc` (or no `sort:` reversal) keeps the **newest** buckets.
- `sort:time:asc` keeps the **oldest**.
- With no `sort:` at all, the oldest buckets are kept.

This matters on long ranges with narrow buckets: `time:last_30d bucket:5m` spans 8640
buckets, so `limit:100` returns a fraction of the window either way. Widen the bucket
rather than raising the limit -- `bucket:1h` over 30 days is 720 buckets.

### Flow volume across buckets

A flow record carries the flow's start and end time and is stamped with its end time.
For `in:flows` and `in:attributed_flows`, a bucketed `agg:sum`, `rate` or `rate_sum`
over a byte or packet field (`bytes_total`, `bytes_in`, `bytes_out`, `packets_total`,
`packets_in`, `packets_out`) spreads each flow over the buckets its interval
overlaps, in proportion to the overlap. A five-minute flow on `bucket:1m` adds a fifth
of its bytes to each of five buckets instead of all of them to the bucket it ended
in. `stats:"sum(bytes_total) as bytes by time:1m"` is spread the same way.

- The total is preserved exactly. A flow that started before the window adds only
  the part that falls in the window's buckets.
- A flow with no start time, with zero duration, or that fits inside one bucket is
  counted in its own bucket, as before.
- One flow covers at most 240 buckets. When the window holds more buckets than that
  and a flow is longer, the part of its in-window share before those 240 buckets is
  added to the earliest of them.
- Other aggregates (`count`, `avg`, `min`, `max`) still count each flow once, in the
  bucket it ended in.
- Buckets of a whole number of hours, when the hourly rollup can answer the query,
  count each flow in the hour it ended. The raw table answers the same query the
  same way, so the two sources agree. The cost is that the part of a flow that ran
  before an hour boundary appears in the hour it ended.

## Target queries

For Host Health, use the [Sysmon targeting rules](./sysmon-profiles.md#profile-targeting-srql).
The general rules below apply to features that page through query results.

A target query is SRQL that says which records a feature acts on: the devices a
credential rule, SNMP profile, visibility profile, sweep group,
composite check, availability source profile, reverse-DNS cohort, ephemeral
expiry exclusion or MTR policy covers, the agents an add-on profile assigns,
and the inputs of a plugin target policy or producer schedule. The control
plane reads a target query's whole selection, a page at a time with its own
page limit, and acts on every record it matches.

Tokens that bound or reshape a result therefore have no effect in a target
query. Saving a target query that contains one fails with an error naming it:

| Token | Why it is refused |
| --- | --- |
| `limit:` | The whole selection is always read, so a limit would be ignored. Narrow the selection with filters. |
| `stats:`, `rollup_stats:`, `other:` | They return aggregate rows, not records to target. |
| `bucket:` / `downsample:` | They return time-bucketed series, not records to target. |

`sort:` is allowed. It does not change which records match. A paged read of
`devices` or `agents` appends `sort:uid:asc`. With no other sort, that is the
uid order under [Sorting and pagination](#sorting-and-pagination), so the
cursor-offset cap does not apply. An operator-supplied sort stays first and
that read keeps offset cursors, including the cap. `time:` is a filter and is
allowed.

The restrictions on result controls apply when you save or edit a query.
Readers still read the whole selection for older queries.

Plugin inputs support `agents`, `devices` and `interfaces`. The query must
select the entity declared by the input. ServiceRadar checks this when you
save a new or changed input query in a plugin target policy and when it
resolves the input, including previously saved inputs.

## Queryable entities

Target data with `in:<entity>`. Each entity exposes its own set of filterable
fields; using a field that the entity does not support returns an
`unsupported filter field` error naming the offending field.

| Entity (`in:`) | Aliases | Description |
|----------------|---------|-------------|
| `devices` | `device`, `device_inventory` | Device inventory and current state |
| `transceivers` | | Current optical readings, health and directional margins by port |
| `device_sensors` | | Current hardware sensor readings and status |
| `device_hardware_entities` | | Physical inventory, including field-replaceable units |
| `device_hardware_resources` | | Hardware resource utilization, including TCAM |
| `billing_accounts` | | Traffic billing accounts and commitments. Requires `accounting.view`. |
| `billing_periods` | | Traffic usage and overage by billing period. Requires `accounting.view`. |
| `power_topology` | | Connections between power equipment. Requires `accounting.view`. |
| `power_billing_accounts` | | Power billing scopes and rates. Requires `accounting.view`. |
| `power_metrics` | | SNMP power readings. Both raw and bucketed queries include the start time and exclude the end time. Use `in:power_metrics time:last_1h bucket:5m agg:avg` for five-minute averages. Requires `accounting.view`. |
| `network_config_revisions` | -- | One row per capture, including repeated captures of the same revision. |
| `network_config_stanzas` | -- | Stanzas compared with the linked previous revision, including unchanged and removed stanzas. |
| `network_config_compliance` | -- | Configuration compliance results by device and rule pack. |
| `ncm_executions` | -- | Fleet executions by kind, state, and vendor syntax. |
| `device_availability_history` | `device_availability_transitions`, `availability_history` | Merged device availability changes: each row is `from_state` from `from_since` until `changed_at`, then `to_state`. Row listing only; `stats:`, `rollup_stats:` and `bucket:` are refused. Requires `devices.view`. |
| `deleted_device_sightings` | | What still finds a device that an operator deleted, one row per device and observer. Row listing only; `stats:`, `rollup_stats:` and `bucket:` are refused. Requires `devices.view`. See [fields](#deleted_device_sightings). |
| `events` | `activity` | Normalized OCSF events and activity |
| `anomaly_episodes` | | Current and closed detector episodes. Requires `observability.events.view`. |
| `anomaly_transitions` | | Recorded episode changes and detector evidence. Requires `observability.events.view`. |
| `security_events` | | Control-plane security audit log. Requires `settings.audit.view`. |
| `logs` | -- | Application and system logs (OpenTelemetry) |
| `threat_intel_matches` | `threat_intel_match`, `ioc_matches`, `ioc_match` | Current IP/CIDR cache-to-indicator memberships. Requires `observability.netflow.view`. |
| `flows` | `flow`, `network_activity` | NetFlow / network activity records (raw 5-tuples) |
| `attributed_flows` | `attributed_flow`, `flow_attributions`, `flow_attribution` | Flows joined with host process context (and optional public VIP owner) |
| `public_endpoints` | -- | Kubernetes public VIP / Gateway ownership inventory (current snapshot) |
| `websites` | `website`, `web_properties`, `web_property` | L7 web property inventory (canonical origin, edge provider, TLS posture, RUM settings). Kept separate from `devices`. Requires `devices.view`. |
| `rum` | `rum_beacons`, `rum_beacon` | Boomerang Real User Monitoring beacons. Read from StarRocks when it is enabled, otherwise from CNPG. Requires `observability.metrics.view`. |
| `camera_sources` | `camera_source`, `cameras`, `camera` | Camera inventory with availability and viewable stream profiles, limited to the cameras the caller may view. |
| `services` | `service` | Observed services and their availability |
| `gateways` | `gateway` | Gateway/agent operational state |
| `addon_statuses` | `addon_status` | Observed native add-on reports. Requires `devices.view`. |
| `addon_fleet` | `addon_fleets` | Native add-on assignments, observed health, freshness and version drift per agent. Requires `devices.view`. |
| `plugin_fleet` | `plugin_fleets` | WASM plugin assignments and current runtime evidence, one row per owner of a plugin on a partition and agent. Requires `plugins.view`. |
| `interfaces` | `interface`, `discovered_interfaces` | Discovered network interfaces (time-series) |
| `bmp_events` | `bmp_event`, `bmp_routing_events` | BGP Monitoring Protocol (BMP) routing events |
| `bmp_peer_sessions` | `bmp_peer_session`, `bgp_peer_sessions`, `bgp_peer_session`, `bmp_peers` | Current BGP peer session state projected from BMP (`platform.bmp_peer_sessions`). Requires `observability.events.view`. |
| `bgp_peers` | | [Unified BGP peers](./bgp-routing.md#routing-control-plane) across BMP, gNMI and SNMP. Requires `observability.events.view`. |
| `igp_adjacencies` | | IS-IS and OSPF neighbors. Requires `observability.events.view`. |
| `bfd_sessions` | | BFD session state and flap counts. Requires `observability.events.view`. |
| `l2vpn_services` | | Current L2VPN service inventory. `mac_fdb_utilization_pct` is capped at 100% and returns `null` for a missing or nonpositive limit. Requires `observability.events.view`. |
| `vlans` | | Per-device VLANs and distinct learned MAC counts. Requires `devices.view`. |
| `stp_ports` | | Spanning tree port state. Requires `devices.view`. |
| `arp_entries` | | IPv4 ARP and IPv6 neighbor mappings. Requires `devices.view`. |
| `fdb_entries` | | MAC forwarding entries by VLAN and port. Requires `devices.view`. |
| `subnets` | | One row per distinct nonempty prefix on each interface in the device's latest configuration revision. A dual-stack interface has separate IPv4 and IPv6 `cidr` rows. For utilization, see [Subnet Explorer](./discovery.md#switching-inventory-and-subnet-explorer). Requires `devices.view`. |
| `horizon_outages` | | Horizon internet outages (`serviceradar.horizon_outages`). StarRocks-only (`:starrocks_required` when StarRocks is disabled). Row listing only. Requires `observability.events.view`. |
| `horizon_bgp` | | Horizon BGP anomalies and watchlist events (`serviceradar.horizon_bgp_events`). StarRocks-only (`:starrocks_required` when StarRocks is disabled). Row listing only. Requires `observability.events.view`. |
| `horizon_zombies` | | Horizon BGP zombie route episodes (`serviceradar.horizon_bgp_zombies`). StarRocks-only (`:starrocks_required` when StarRocks is disabled). Row listing only. Requires `observability.events.view`. |
| `horizon_paths` | | Horizon path hop telemetry (`serviceradar.horizon_path_hops`). StarRocks-only (`:starrocks_required` when StarRocks is disabled). Row listing only. Requires `observability.traces.view`. |
| `horizon_isp_accountability` | | Hourly per-ASN, per-target ISP accountability rollups (`serviceradar.horizon_isp_accountability_mv`, 1-minute async materialized view). StarRocks-only (`:starrocks_required` when StarRocks is disabled). Row listing only. Requires `observability.events.view`. |
| `alerts` | `alert` | Generated alerts |
| `cpu_metrics` | `cpu` | CPU utilization time-series |
| `memory_metrics` | `memory` | Memory utilization time-series |
| `disk_metrics` | `disk` | Disk utilization time-series |
| `process_metrics` | `processes` | Per-process CPU/memory time-series |
| `timeseries_metrics` | `timeseries` | Generic time-series metrics (incl. SNMP) |
| `timeseries_metric_interface_hourly` | `timeseries_metrics_interface_hourly`, `interface_metrics_hourly` | Hourly interface counter rollups keyed by device and `if_index` (configurable retention, default 395 days; see `core.observabilityRetention.hourlyRollupDays`) |
| `timeseries_metric_disk_hourly` | `timeseries_metrics_disk_hourly` | Hourly `sysmon.disk` gauge rollups keyed by device and mount point (configurable retention, default 395 days; see `core.observabilityRetention.hourlyRollupDays`) |
| `snmp_metrics` | `snmp` | SNMP-collected metrics |
| `gnmi_metrics` | `gnmi_metric`, `gnmi` | gNMI streaming metrics (`metric_type = "gnmi"`: interfaces, RoCEv2 QoS, Optics DOM, collector self-telemetry) |
| `netperf_metrics` | `netperf` | active network performance metrics (shares the time-series schema) |
| `otel_metrics` | `metrics` | OpenTelemetry span-derived metrics |
| `traces` | `otel_traces`, `trace_spans` | OpenTelemetry trace spans |
| `otel_trace_summaries` | `trace_summaries`, `traces_summaries` | See the [OTel storage model](./otel.md#storage-model) and [summary filters](#otel_trace_summaries). |
| `otel_services` | -- | Catalog of OTel `service.name` values that reported logs, traces or metrics (not monitored service checks; see `services`). Requires at least one of `observability.logs.view`, `observability.traces.view`, `observability.metrics.view`. |
| `composite_results` | `composite_check_results`, `composite_verdicts` | Composite-check evaluations. Row queries return per-device verdicts; `stats:count()` groups by check / verdict / vantage (`input_*`). |
| `endpoint_packages` | `endpoint_package`, `packages`, `endpoint_inventory` | Current and historical endpoint software inventory (installed packages, CPE arrays) |
| `endpoint_vulnerability_assessments` | `endpoint_vulnerability_assessment`, `package_vulnerabilities`, `vulnerability_matches`, `cve_matches`, `advisory_matches` | Stable device/package/CVE assessments, including candidates and resolved history. |

The four Network Configuration Management entities (`network_config_*` and
`ncm_executions`) require `ncm.configs.view` and return rows only. They reject
`stats:`, `rollup_stats:`, `bucket:`, and unsupported sort fields. To see
added, modified, or removed stanzas in chronological order, use
`in:network_config_stanzas changed:true sort:captured_at:asc`.

Filter both revisions and stanzas by `config_format`. For example,
`in:network_config_revisions config_format:yang_json_ietf transport_used:gnmi`
selects captures with an effective transport of gNMI. On revision rows,
`transport_used` uses `capture_transport_used` when present and falls back
to `revision_transport_used`. Use `transport_used:unknown` when both are missing.

To find masked imports, use
`in:network_config_revisions transport_used:external_ncm secrets_masked:true sort:external_revision_id:asc`.
All three fields support filtering and sorting. The provider's
`external_revision_id` and `secrets_masked` describe this capture, even if
identical content reused an existing revision. Check `revision_secrets_masked`
for the revision's restore restriction. The filter `source:opentext-nom`
matches both the legacy source and `wasm:opentext-nom`.

On revisions, `yang_models` matches model names and `scope_paths` matches
paths with an optional origin, such as `scope_paths:"openconfig:/interfaces"`.
Sorting by either field uses the first model name or first path. On stanzas,
use `yang_path` to filter or sort by the canonical path.

> The engine also exposes specialized entities -- device graph (`device_graph`),
> topology graph (`graph`, alias `graph_dql`), device updates (`device_updates`),
> Wi-Fi site mapping (`wifi_sites`, `wifi_access_points`, ...), virtualization
> (`virtualization_hosts`, `virtualization_guests`, ...), and field-survey
> datasets. They use the same `key:value` grammar described above.
>
> Both graph entities read the Dgraph topology graph. `in:graph dql:"..."`
> takes a read-only DQL query string rather than field filters and refuses
> mutations. `in:device_graph device_id:"..."` returns one device, its
> interfaces, and the peer interfaces its current `CONNECTS_TO` evidence
> reaches; `include_topology:false` omits the interfaces. The topology graph
> holds no collector, service or capability vertices, so those arrays are
> empty and `collector_owned:true` is refused. `in:graph` selected the device
> neighborhood in earlier releases; that entity is now reachable only as
> `in:device_graph`.
>
> The query bar, the query API and MCP run both entities against Dgraph, the
> same as the standalone Rust engine; neither is SQL. They need the Dgraph
> connection (`DGRAPH_URL`, or `DGRAPH_HOST`): without it a query returns an
> error that names Dgraph, never an empty result. Their results are not
> paginated.
>
> `in:graph_cypher` (openCypher against Apache AGE) was retired with AGE and
> now returns an error that names `in:graph` as its replacement.
>
> Optional `in:cases` and `in:recommendations` are not in the table above.
> They appear only in a caller's catalog when a provider is enabled and that
> caller is granted the entity. See
> [Scoped SRQL read adapters](https://github.com/carverauto/serviceradar/blob/staging/docs/srql-provider-reads.md).

## Filterable fields by entity

Each subsection lists the fields you can filter and sort on for that entity. The
subsection heading matches the `in:` name used to select the entity.

### agents

#### Agent certificate fields

For `in:agents`, these nullable certificate fields support filtering and sorting:

| Field | Filter/sort aliases | Meaning |
|-------|---------------------|---------|
| `cert_not_before` | | Certificate validity start |
| `cert_expires_at` | `cert_not_after` | Certificate expiration |
| `cert_serial` | `cert_serial_number` | Certificate serial number |
| `cert_fingerprint_sha256` | `cert_fingerprint` | SHA-256 certificate fingerprint |
| `cert_renewed_at` | `cert_last_renewed_at` | Time a replacement certificate was observed |

Use the canonical field names when reading query results. Timestamp filters
accept `now`, absolute UTC timestamps, or signed durations using `s`, `m`, `h`,
`d`, `w`, and `y` (365 days). A positive duration means now plus the duration;
a negative duration means now minus it. These comparisons differ from a
historical `time:last_7d` window.

```srql
in:agents cert_expires_at:<7d sort:cert_expires_at:asc
in:agents cert_expires_at:<=0d
in:agents cert_expires_at:>0d cert_expires_at:<=7d
in:agents cert_renewed_at:>-7d
```

The first query includes already expired certificates; the third restricts the
results to certificates still valid and expiring within seven days. Missing
certificate timestamps do not match these comparisons. Superseded identities
remain excluded by default. See [certificate operations](./edge-agent-onboarding.md#certificate-lifetime-and-expiry-alerts)
for issuance policy and alert handling.

`in:agents` also supports `stats:"count() as <alias> [by status]"`.

### transceivers, device_sensors, device_hardware_entities, device_hardware_resources

These four entities require `devices.view` and return current state. Scope
any of them to one device with `device_uid` or its alias `device_id`.
Use `GET /api/srql/catalog` for the available fields and operators.

```text
in:transceivers rx_low_margin:true sort:rx_margin_db:asc
in:device_sensors device_uid:"sr:example-switch-01" sort:name:asc
in:device_hardware_entities is_fru:true sort:serial_number:asc
in:device_hardware_resources sort:utilization_pct:desc limit:10
```

The first query finds receivers [near or below their lower threshold](./device-configuration.md#optical-and-hardware-health).
Filtering on `rx_margin_db` alone can match either the upper or lower limit.
When sorting by optical readings or margins, sensor values or resource
utilization, missing values appear last in both directions.

### devices

Device rows include `latitude`, `longitude` and a GeoJSON `location` point
with coordinates in **longitude, latitude** order. The `near` filter takes
**latitude first** and measures distance from the stored device point.
Location filters also apply before grouping in `stats:` queries.

```srql
in:devices near:51.5,0,10km stats:"count() as total by type"
in:devices has_location:false site_code:SITE%
```

Device rows include `uptime_seconds` and `last_reboot_at` when known.

| Field | Aliases | Description |
|-------|---------|-------------|
| `device_id` | `uid` | Unique device identifier |
| `near` | | `latitude,longitude,radius` with a positive radius up to 20,000 km. Units are `m`, `km` (default) or `mi`. The center cannot be `(0, 0)`. |
| `has_location` | | Whether the device has a stored point (`true` or `false`) |
| `location_pinned` | | Whether the operator has [pinned the point](./device-configuration.md#geo-location) (`true` or `false`) |
| `location_source` | | Coordinate source, such as `manual`, `netbox` or `armis`. Supports wildcards. |
| `site_code`, `site_name` | | Site identifier and display name. Both support wildcards. |
| `hostname` | | Device hostname (supports wildcards) |
| `name` | | Device display name (supports wildcards; does not support lists) |
| `ip` | | IP address -- supports wildcards, CIDR (`10.0.0.0/8`), and ranges (`10.0.0.10-10.0.0.50`), including in grouped `stats:` queries |
| `mac` | | MAC address (normalized; supports wildcards) |
| `gateway_id` | `gateway` | Associated gateway ID |
| `agent_id` | | Associated agent ID |
| `type` | `device_type` | Device type |
| `type_id` | | Numeric device type ID |
| `vendor_name` | `vendor` | Device vendor. Use `vendor_name:""` (or `vendor:""`) to match devices with a missing or blank vendor, and `!vendor_name:""` to match devices with a non-blank vendor, in both row and grouped `stats:` queries |
| `model` | | Device model |
| `risk_level` | `risk` | Risk classification |
| `is_available` | `available` | Last decided availability (`true`/`false`). Never null: a device whose state is `unknown` keeps its last decided value. |
| `availability` | | Canonical merged availability: `available`, `unavailable` or `unknown`. The only field that reports `unknown`. |
| `availability_source` | | Source kind that decided the state, e.g. `agent_probe`, `wifi_map` |
| `availability_class` | | Authority class that decided the state: `operator_policy`, `self_report`, `managing_controller`, `active_probe`, `passive_observation`, `inventory_declared` |
| `agent_reachability` | | Fresh probing agents (negative controls excluded): `all` reach the device, `partial` (some do, some do not), `none` (probed, none reach it) |
| `availability_policy` | | Negative-control agents: `violation` (an agent expected to be blocked reaches the device), `verified` (a block is verified), `inconclusive` (an expected block has no fresh result) |
| `available_from_agent` / `unavailable_from_agent` | | The named agent's latest per-agent result is reachable / unreachable |
| `is_active` | `active` | Lifecycle state (`true`/`false`) |
| `is_managed` | | Managed-estate status (`true`/`false`). Equality only (`is_managed:true` / `!is_managed:true`); negation also matches `NULL`. |
| `is_compliant` | | Compliance status (`true`/`false`). Equality only (`is_compliant:true` / `!is_compliant:true`); negation also matches `NULL`. |
| `is_trusted` | | Network trust status (`true`/`false`). Equality only (`is_trusted:true` / `!is_trusted:true`); negation also matches `NULL`. |
| `discovery_sources` | | Sources that discovered the device (array; list form) |
| `first_seen` | `first_seen_time` | When the device was first added. Accepts the same window tokens as `time:` (`last_7d`, `last_30d`, `today`, `[start,end]`). This does **not** change `time:`, which still filters `last_seen_time`. |
| `last_seen` | `last_seen_time` | When the device was last seen. Accepts RFC 3339 timestamps, `time:` window tokens, and comparison operators (`>`, `>=`, `<`, `<=`) in row and grouped `stats:` queries |
| `availability_changed_at` | | When canonical availability last changed (naive UTC). Accepts RFC 3339 timestamps, `time:` window tokens, and comparison operators (`>`, `>=`, `<`, `<=`) in row and grouped `stats:` queries |
| `tags` | | Device tags (JSONB map). Bare `tags:<key>` tests whether the key exists; list form `tags:(a,b)` matches any of them. Sub-key form: `tags.<key>:<value>` |
| `metadata.<key>` | | Match an arbitrary metadata key, e.g. `metadata.integration_type:armis` |
| `cve` | `cve_id` | Device has an active, confirmed, affected assessment for this CVE (EXISTS). Case-insensitive. |
| `kev` | | Device has an active, confirmed, affected KEV assessment (`true`/`false`) |
| `source_retired` | | Record is marked `source_retired` (`true`/`false`); see the control tokens below. Replaces the default that hides marked records. |

Sortable fields include `availability`, `hostname`, `name`, `ip`, `first_seen` /
`first_seen_time`, `last_seen` / `last_seen_time`, `availability_changed_at`
(nulls last), and `type_id`. Without a
`sort:` clause devices are ordered by availability (`available`, then
`unavailable`, then `unknown`), then by IP, then by uid. Rows also return
`availability_decided_by`, `availability_changed_at`, `availability_conflict`,
`availability_agents`, `agents_up`, and `agents_total` (those two counters are
0 when absent). `rollup_stats:inventory_summary` reports `available`,
`unavailable`, and `unknown` from the `device_inventory_counts` keys of those
names; a missing key is 0. There is no `cpe` filter on
`in:devices`; query `in:endpoint_packages`.

Control tokens: `include_inactive:true` returns devices regardless of lifecycle
state; `include_deleted:true` includes soft-deleted records and records marked
`source_retired`; `include_retired:true` includes records marked `source_retired`.

A record is marked `source_retired` when its source retired every id it held and
nothing else identifies it. Device queries and counts hide a marked record until it
is deleted after a grace period, unless the query asks for it with
`include_retired:true`, `include_deleted:true` or a `source_retired:` filter. A
`deleted:` filter does not show marked records.

### deleted_device_sightings

Each row represents one deleted device and one observer, identified by
`observer_kind` and `observer_ref`. A repeat updates the row and increments
`seen_count`. The address, hostname and MAC each retain their most recent
reported value by observation time. A delayed report can therefore update a
hostname without moving `last_seen_at` forward. Restoring the device removes
its rows. The query reads CNPG with StarRocks on or off.

| Field | Aliases | Description |
|-------|---------|-------------|
| `device_uid` | | The deleted device |
| `address` | | Address at which it was found |
| `hostname` | | Hostname the observer last reported |
| `mac` | | Reported MAC in uppercase hexadecimal. Filters accept other MAC notations. Agent check-ins omit locally administered MACs. |
| `observer_kind` | | `sweep`, `mapper`, `sync`, `camera` or `agent` |
| `observer_ref` | | Sweep group ID, discovery job ID, plugin assignment ID, integration reference or agent ID. Mapper and camera reports use the reporting agent when the job or assignment is missing. Sync reports use the agent-stamped assignment ID first, then `sync_service_id`, source instance, `integration_source_id` or source name, in that order. |
| `acknowledged` | | `true` after an operator chose to keep the device deleted or added a new device at its address. Returns to `false` when the reported hostname or MAC changes |
| `acknowledged_by` | | The operator who acknowledged it |
| `seen_count` | | How often the observer found the device |
| `first_seen_at` / `acknowledged_at` | | RFC3339 timestamps; accept `>`, `>=`, `<` and `<=` |
| `last_seen_at` | | Last time the observer found the device. Accepts the same RFC3339 comparisons. The `time:` range applies to this field. |
| `id` | | Sighting UUID |

Use a single value per filter for `acknowledged`, `seen_count` and the three
timestamps. Ordered comparisons apply only to the count and timestamps.
Text filters accept equality, negation, lists of exact values and single
patterns with `%` wildcards.

The result includes `acknowledged_hostname` and `acknowledged_mac` for comparison
with the current report. These values reflect the last acknowledgement, even
if `acknowledged` is now `false`. They cannot be used as filters.

Each row also returns the deleted device's own `device_name`, `device_hostname`,
`device_ip` and `device_mac`, with `deleted_at`, `deleted_by` and
`deleted_reason`. Compare them with the reported values to tell the deleted
device from another one that now uses its address. These fields cannot be
filtered; use `in:devices deleted:true` for that.

Sortable fields: `last_seen_at` (default, descending), `first_seen_at`,
`acknowledged_at`, `seen_count`, `device_uid`, `observer_kind`, `observer_ref`,
`address`, `hostname`, `acknowledged`. Acknowledged rows are included unless you
filter them out.

```srql
in:deleted_device_sightings observer_kind:sweep acknowledged:false sort:last_seen_at:desc
in:deleted_device_sightings address:192.0.2.10
in:deleted_device_sightings last_seen_at:>=2026-01-02T00:00:00Z
```

### events

| Field | Aliases | Description |
|-------|---------|-------------|
| `id` | | Event UUID. Use `id:(uuid1,uuid2)` to match any of 1 to 20 UUIDs across both telemetry backends. |
| `device_id` | `uid`, `device_uid`, `source_device_uid` | Associated device |
| `class_uid` | | OCSF class UID |
| `category_uid` | | OCSF category UID |
| `type_uid` | | OCSF type UID |
| `activity_id` | | Activity ID |
| `activity_name` | | Activity name |
| `severity_id` | | Numeric severity ID |
| `severity` | | Severity label |
| `message` | `short_message` | Event message |
| `log_name` | | Log name or subject |
| `log_provider` | | Log provider |
| `log_level` | | Log level |
| `status` | | Status label |
| `status_id` | | Numeric status ID |
| `status_code` | | Status code |
| `status_detail` | | Status detail |
| `trace_id` | | OpenTelemetry trace ID |
| `span_id` | | OpenTelemetry span ID |
| `episode_uid` | | Anomaly episode UID (`metadata.service_radar.episode_uid`; exact equality and lists only; negation keeps events without the key) |
| `source_event_id` | | Source event ID on fired alert events (`unmapped.source_event_id` or `metadata.serviceradar.diagnostics.source.source_event_id`; exact equality and lists only; negation keeps events without the key) |
| `repository` | | GitHub repository in `owner/name` form |
| `endpoint_id` | | Webhook endpoint UUID |
| `outcome` | | Normalized result (`failure`, `success` or `neutral`) |
| `environment` | | Deployment environment |
| `workflow_id` | | GitHub workflow ID |
| `head_branch` | | Branch of the workflow run |

These six webhook filters match exact values or lists in
`unmapped.log_attributes`. Negation keeps events that lack the field.

Sortable fields: `time` (aliases `event_timestamp`, `timestamp`).

Grouped counts (`stats:"count() as <alias> by <field>, ..."`) work on both CNPG
and StarRocks, grouping by `severity_id`, `log_name`, or `device` (alias
`device_uid`).

Time window behavior: `in:events` defaults to `time:last_1h` when no `time:`
clause is specified (maximum span `90d`). On `/observability/events`, the
severity summary cards default to `last_7d` when a query omits `time:`, so add
an explicit `time:last_24h` or `time:last_7d` clause (or use the `1h` / `24h` /
`7d` time-window controls) when searching older events.

Camera events emitted by the AXIS Wasm plugin and the native NATS MQTT
ingestion pipeline use `log_provider:axis-camera` with `log_name:vapix_events`
(VAPIX WebSocket, sampled or live) or `log_name:mqtt_events` (NATS MQTT push):

```srql
in:events log_provider:axis-camera time:last_24h sort:time:desc
in:events log_provider:axis-camera log_name:mqtt_events time:last_24h sort:time:desc
in:events log_provider:axis-camera log_name:vapix_events time:last_7d sort:time:desc
in:events device_uid:"sr:example-camera" time:last_24h sort:time:desc
```

### anomaly_episodes and anomaly_transitions

```text
in:anomaly_episodes device_uid:"sr:example" detector:spike status:open time:last_7d limit:25
in:anomaly_transitions episode_uid:"example-episode" sort:observed_at:asc limit:50
```

Use the returned `episode_uid` to follow the history of one detector. Both
entities accept `device_uid`, `episode_uid`, `detector`, `metric_name` and
numeric `if_index`. Episodes also accept `finding_uid`, `metric_class`,
`status`, `severity_id` and `peak_severity_id`. Transitions accept
`transition`. `anomaly_transitions` is a row-only query; `anomaly_episodes`
supports both paginated row queries and `stats:` with `count()` and
`count(distinct device_uid)` (alias `device_id`), optionally grouped by
`device_uid`, `severity_id`, `peak_severity_id`, `metric_class` or `status`.

Time filters apply to `last_seen_at` for episodes and `observed_at` for
transitions. The default is the last seven days unless an exact episode UID
is supplied. Newest rows come first. An episode can also sort on `opened_at`,
`severity_id`, `peak_severity_id` or `peak_score`. Missing transition evidence
does not imply a normal sample or a recovery.

### security_events

`in:security_events` reads the control-plane security
log behind Settings -> Audit -> Events. It requires `settings.audit.view`;
permission to read OCSF `events` or `security_findings` does not grant access.

Filters: `kind`, `severity`, `actor_id`, `ip`, `route`, `correlation_id`, `id`,
and `search`. Dedicated fields support equality, lists and `%` wildcards.
`search` matches a literal, case-insensitive substring across actor ID, IP,
route and correlation ID. Lists match any of the search terms; negation excludes
all matching terms. The builder offers equality and inequality for literal search.
Details are returned but cannot be searched or sorted.
Severity values are `info`, `warning` and `critical`; the catalog publishes the
current kind vocabulary.

The default time window is the last 24 hours. Results default to
`occurred_at DESC, id DESC`; explicit sorts also include an ID tie-breaker.
Limits and SRQL cursors follow the standard bounded pagination contract.

```text
in:security_events time:last_7d kind:login_failed severity:critical limit:25
in:security_events ip:192.0.2.8 route:/login time:last_24h
in:security_events search:invented-correlation limit:25
```

The Settings page displays 25 rows per page using timestamp/ID keyset cursors.
Filters survive paging; changing filters or clearing them returns to page 1.
Page 1 refreshes from storage on live notifications, so delayed or duplicate
notifications preserve ordering. Older pages pause live updates. Relative time
windows move with the current time; custom From/To values use UTC. Clear all
restores the last-24-hours window. Neither the page nor SRQL computes a total
count or loads the whole event set.

### logs

| Field | Aliases | Description |
|-------|---------|-------------|
| `id` | | Log record identifier |
| `device_id` | `uid` | Resolves a device UID through inventory and matches the log fields described below. |
| `source_device_uid` | | Matches device identity values in log or resource attributes without consulting inventory. |
| `gateway_id` | | Associated gateway ID |
| `agent_id` | | Associated agent ID |
| `trace_id` | | OpenTelemetry trace ID |
| `span_id` | | OpenTelemetry span ID |
| `service_name` | `service` | Emitting service |
| `service_version` | | Service version |
| `service_instance` | | Service instance identifier |
| `source` | | Log source |
| `source_ip` | | Emitter IP (syslog `_remote_addr` / `source_ip`) |
| `scope_name` | | Instrumentation scope name |
| `scope_version` | | Instrumentation scope version |
| `severity_text` | `severity`, `level` | Severity text (e.g. `error`, `warn`) |
| `severity_number` | | Numeric severity |
| `body` | `message` | Log message body |

On both CNPG and StarRocks, `in:logs device_id:"..."` checks `source` and
`source_ip` against inventory, including interface addresses for `source_ip`.
It also matches the device hostname and registered hostname identifiers
against `service_name` and `resource_attributes["host.name"]`. Display names
and IP identifiers do not participate in these two hostname checks.
With `!device_id`, a missing hostname or service name does not exclude an
otherwise unrelated log.

Sortable fields: `timestamp`, `severity_number`.

### threat_intel_matches

Current AlienVault OTX (and other IP/CIDR feed) matches. One row is one
endpoint-to-indicator membership. `evaluated_at` is cache lookup time, not flow
observation time. `indicator_match_count` is how many indicator CIDRs contain
that endpoint, not how many flows hit it.

| Field | Notes |
|---|---|
| `observed_ip` / `ip` | Cached endpoint |
| `source` | Feed source (`alienvault_otx`, ...) |
| `indicator` | CIDR or IP |
| `severity` | Integer comparison |
| `stale:true` | Expired cache/indicator rows, labeled rather than mixed into the default |

Default sort: `evaluated_at DESC, observed_ip, indicator_id`. Default query
excludes expired rows.

```srql
in:threat_intel_matches source:alienvault_otx sort:evaluated_at:desc limit:100
```

### flows

| Field | Aliases | Description |
|-------|---------|-------------|
| `device_id` | | Associated device |
| `src_endpoint_ip` | `src_ip` | Source IP (supports wildcards) |
| `dst_endpoint_ip` | `dst_ip` | Destination IP (supports wildcards) |
| `ip` | `endpoint_ip` | Matches **either** endpoint -- all traffic to or from an address |
| `cidr` | | Matches flows with **either** endpoint inside a CIDR block |
| `conversation_a_ip` | `conversation_min_ip` | Canonical first endpoint for bidirectional conversation grouping |
| `conversation_b_ip` | `conversation_max_ip` | Canonical second endpoint for bidirectional conversation grouping |
| `src_cidr` | | Source CIDR containment match |
| `dst_cidr` | | Destination CIDR containment match |
| `src_endpoint_port` | `src_port` | Source port |
| `dst_endpoint_port` | `dst_port` | Destination port |
| `port` | `endpoint_port` | Matches **either** endpoint port -- e.g. `port:22` for SSH regardless of direction |
| `threat_matched` | | Live cache match on either flow endpoint. Interactive queries default to `time:last_24h` |
| `threat_source` | | Feed source on the live cache row |
| `threat_indicator` | | IP or CIDR of the matching indicator |
| `threat_observed_ip` | | Specific cached endpoint IP |
| `threat_severity` | | Compare live `max_severity` |
| `protocol_name` | | Protocol name |
| `protocol_num` | `proto` | Protocol number |
| `protocol_group` | `proto_group` | Protocol group |
| `direction` | | Flow direction |
| `direction_label` | | Flow direction label |
| `dst_service_label` | | Destination service label |
| `flow_source` | `collector` | Exporter protocol (`NetFlow v5`, `NetFlow v9`, `IPFIX`, `sFlow v5`) |
| `app` | | Derived application classification label |
| `sampler_address` | | Flow exporter / sampler address |
| `exporter_name` | | Resolved exporter name |
| `in_if_name` | | Ingress interface name |
| `out_if_name` | | Egress interface name |
| `in_if_speed_bps` | | Ingress interface speed (bps) |
| `out_if_speed_bps` | | Egress interface speed (bps) |

Sortable fields: `time`, `bytes_total`, `packets_total`, `bytes_in`, `bytes_out`,
`packets_in`, `packets_out`.

Examples:

```srql
in:flows time:last_24h port:22 sort:time:desc limit:50
in:flows time:last_24h ip:198.51.100.10 sort:time:desc limit:50
in:flows time:last_1h dst_port:(443,8443)
```

Do **not** write `(dst_port:22 OR src_port:22)` -- use `port:22` instead.

### attributed_flows

NetFlow rows that have been joined with host process attribution (netprobe) and,
when applicable, Kubernetes public VIP / Gateway ownership. Prefer this entity
when you need process, pod, or public-endpoint owner fields in the UI.

Row queries for both `in:flows` and `in:attributed_flows` return attribution
directly from StarRocks `ocsf_network_activity` columns, including `partition`,
`agent_id`, `uid`, `container_id`, and `public_endpoint`. Flow Details reads
these columns; there is no `ocsf_payload.attribution` fallback. Existing rows
with stored attribution need no backfill to display it.

| Field | Aliases | Description |
|-------|---------|-------------|
| *(all core `flows` endpoint fields)* | | `src_ip`, `dst_ip`, `ip`, `port`, `src_port`, `dst_port`, `protocol_*`, ... |
| `attribution_status` | `status` | `attributed` (has process pid) or `unmatched` |
| `process` | `process_name`, `comm` | Process name from host socket join |
| `pid` | `process_pid` | Process id |
| `cmdline` | `redacted_cmdline` | Redacted command line |
| `uid` | | Process uid |
| `container_id` | | Container id when known |
| `agent_id` | | Host agent that reported the process |
| `pod_name` | | Workload identity pod name |
| `pod_namespace` | `namespace` | Workload identity namespace |
| `container_name` | | Container name |
| `image` | `image_ref` | Container image |
| `service_name` | `public_endpoint_service`, `k8s_service` | Public endpoint Service / route target name |
| `gateway_name` | `public_endpoint_gateway` | Gateway API gateway name |
| `exposure_class` | `public_endpoint_class` | e.g. `Gateway`, `LoadBalancer` |
| `route_name` | `public_endpoint_route` | HTTPRoute / GRPCRoute name |
| `public_endpoint_namespace` | | Namespace of the public endpoint owner |

Sortable fields: same as `flows` (`time`, byte/packet totals).

Examples:

```srql
in:attributed_flows time:last_24h ip:198.51.100.10 sort:time:desc limit:50
in:attributed_flows time:last_24h service_name:serviceradar-web sort:time:desc limit:50
in:attributed_flows time:last_24h port:22 sort:time:desc limit:50
in:attributed_flows time:last_1h attribution_status:attributed process:sshd
```

**Raw vs attributed:** `in:flows port:22` can return hundreds of SSH 5-tuples
while `in:attributed_flows port:22` is empty if no host process join landed on
those sockets. Public VIP ownership (`service_name:`, `exposure_class:`) only
appears after the central correlator populates the `public_endpoint` column.

### public_endpoints

Current Kubernetes public VIP inventory (LoadBalancer / Gateway / ExternalIP).
Not a time-series entity -- omit or ignore `time:` for inventory scans.

| Field | Aliases | Description |
|-------|---------|-------------|
| `ip` | | Public VIP address |
| `hostname` | | Hostname if recorded |
| `port` | | Listener port |
| `protocol` | | e.g. `TCP` |
| `namespace` | | Kubernetes namespace |
| `cluster_id` | | Cluster id |
| `exposure_class` | | `Gateway`, `LoadBalancer`, ... |
| `service_name` | | Service or route backend name |
| `gateway_name` | | Gateway name |
| `route_name` | | Route name |

Examples:

```srql
in:public_endpoints port:22 limit:50
in:public_endpoints exposure_class:Gateway sort:ip:asc
in:public_endpoints ip:198.51.100.10
```

### camera_sources

Camera inventory includes each camera's owning device, availability and
relay-eligible stream profiles. Requires `devices.cameras.view`, fleet-wide or
through a [device group grant](./rbac-and-roles.md#managing-device-groups-and-grants).
SRQL rejects queries without a camera scope. It applies the caller's scope
before counting, grouping or paginating results. A retired camera can still match
`viewable:true` if it has such a profile, but it cannot open a live relay.
`source_url`, per-profile `source_url_override`, and `metadata` are never
returned. RTSP URLs often embed credentials, and the relay opens the upstream
stream on the agent, so a viewer never needs them. Filtering or sorting on those
fields is rejected. Not a time-series entity; `time:` filters on `updated_at`.

[Removed cameras](./vantage.md#missing-and-removed-cameras) are hidden by
default. Use `include_retired:true` (or `include_deleted:true`) to include
them. Filtering on `lifecycle_state` or `retired_reason` also disables the
default exclusion. Missing cameras stay listed with `availability_status`
`missing`, so `availability:available` never matches them.

| Field | Aliases | Description |
|-------|---------|-------------|
| `display_name` | `name` | Camera display name |
| `vendor` | | Camera vendor, e.g. `ubiquiti`, `axis` |
| `vendor_camera_id` | `camera_id` | Vendor-side camera identifier |
| `device_uid` | `device_id`, `uid` | Owning device |
| `sensor_kind` | | `camera` or `radar`. A source whose plugin reports no kind is a `camera` |
| `availability_status` | `availability`, `status` | e.g. `available`, `unavailable` |
| `assigned_agent_id` | `agent_id` | Agent that pulls the stream |
| `assigned_gateway_id` | `gateway_id` | Last known gateway on the relay path; a hint, since opening a relay resolves the agent's live gateway |
| `last_event_type` | | Type of the camera's last event |
| `viewable` | `relay_eligible`, `has_viewable_profile` | `true` for cameras with at least one relay-eligible profile |
| `lifecycle_state` | `lifecycle` | `active`, `missing` or `retired`; derived (retired wins over missing). Supports `!` and lists |
| `retired_reason` | | `device_deleted`, `vendor_removed` or `operator_removed` |
| `group` | | Device group name or id. Matches cameras whose device is in the group or a descendant, through any membership. Names are case-sensitive; use `%` for a case-insensitive pattern |
| `tags.<key>` | | Value of a tag on the owning device. The key is case-sensitive |
| `region` | | Region of the owning device |
| `model` | | Model of the owning device |
| `include_retired` | | Control token: `true` also returns retired cameras |

Each row also carries `missing_since`, `retired_at`, `retired_reason` and
`lifecycle_state`, and can be sorted by `id`, `missing_since` or `retired_at`.

`stats:"count() as <alias> [by <field>, ...]"` counts the same cameras, grouped by
`vendor`, `device_uid`, `availability_status`, `lifecycle_state`,
`assigned_agent_id`, `region` or `model`. Groups come largest first by default.
You can sort by the count alias or a field in the query's `by` clause.
SRQL rejects other sort fields. The grouping fields break ties.

Each row carries `stream_profiles`: a list of `{id, profile_name, vendor_profile_id,
codec_hint, container_hint, rtsp_transport, last_seen_at}` for relay-eligible
profiles only.

Examples:

```srql
in:camera_sources viewable:true sort:display_name:asc
in:camera_sources lifecycle_state:active availability:available vendor:ubiquiti
in:cameras device_uid:(dev-a,dev-b)
in:cameras lifecycle_state:missing sort:missing_since:asc
in:cameras include_retired:true retired_reason:operator_removed
in:cameras group:"Gate B12" tags.zone:entrance
in:cameras sensor_kind:radar
in:cameras region:west stats:"count() as total by availability_status"
```

### services

| Field | Aliases | Description |
|-------|---------|-------------|
| `service_name` | `name` | Service name |
| `service_id` | `uid` | Service identifier |
| `service_type` | `type` | Service type |
| `gateway_id` | | Associated gateway ID |
| `agent_id` | | Associated agent ID |
| `partition` | | Partition identifier |
| `message` | | Status message |
| `available` | | Availability (`true`/`false`) |

Sortable fields: `timestamp` / `last_seen`, `service_name` / `name`,
`service_type` / `type`.

### gateways

| Field | Description |
|-------|-------------|
| `gateway_id` | Gateway identifier |
| `status` | Gateway status |
| `component_id` | Component identifier |
| `registration_source` | Registration source |
| `spiffe_identity` | SPIFFE identity |
| `created_by` | Creator identifier |
| `is_healthy` | Health status (`true`/`false`) |

Sortable fields: `last_seen`, `first_seen`, `first_registered`, `gateway_id`,
`status`, `agent_count`, `checker_count`, `updated_at`.

### interfaces

Interface observations are stored as time-series data. Use `latest:true` to return
the most recent record per interface. The optional `transceiver` object shows
current optical state, even when the interface observation is older.

| Field | Aliases | Description |
|-------|---------|-------------|
| `device_id` | | Device identifier |
| `device_ip` | `ip` | Device IP address |
| `interface_uid` | | Stable interface identifier (per device) |
| `gateway_id` | | Associated gateway ID |
| `agent_id` | | Associated agent ID |
| `if_name` | | Interface name |
| `if_descr` | `description` | Interface description |
| `if_alias` | | Interface alias |
| `if_index` | | Interface index (ifIndex) |
| `if_type` | | Interface type identifier (ifType) |
| `if_type_name` | | Interface type (human-readable) |
| `interface_kind` | | Classification (physical, virtual, loopback, tunnel, ...) |
| `if_phys_address` | `mac` | Physical (MAC) address |
| `if_admin_status` | `admin_status` | Administrative status |
| `if_oper_status` | `oper_status`, `status` | Operational status |
| `prev_if_oper_status` | | Operational status recorded prior to the last transition |
| `oper_status_changed_at` | | When `if_oper_status` last changed (naive UTC; accepts RFC 3339 timestamps, `time:` windows, and comparison operators) |
| `last_up_at` | | When `if_oper_status` was last observed up (`1`) (naive UTC; accepts RFC 3339 timestamps, `time:` windows, and comparison operators) |
| `if_speed` | `speed`, `speed_bps` | Interface speed |
| `mtu` | | Interface MTU |
| `duplex` | | Interface duplex |
| `ip_addresses` | `ip_address` | IP addresses assigned to the interface (list form) |
| `classifications` | `classification` | Interface classification tags (array overlap) |
| `has_neighbor` | | Whether a discovered topology neighbor link exists (`true`/`false`) |

Rows also include `oper_status_changed_at`, `prev_if_oper_status`, and
`last_up_at`.

Sortable fields: `timestamp`, `device_ip`, `device_id`, `interface_uid`, `if_name`,
`if_descr`, `if_index`, `if_type`, `if_type_name`, `interface_kind`, `speed_bps`,
`mtu`, `oper_status_changed_at`, `prev_if_oper_status`, `last_up_at` (the three
transition fields sort nulls last).

`stats:"count() as <alias> [by <field>, ...]"` counts interfaces (with or
without `latest:true`) and supports grouping by `device_id`, `if_oper_status`
(`oper_status`, `status`), `if_admin_status` (`admin_status`), and `tags.site`.

### bmp_events

`in:bmp_events` is how you query BGP routing data -- peer events and prefix
advertisements collected via the BGP Monitoring Protocol (BMP).

| Field | Description |
|-------|-------------|
| `id` | Event identifier |
| `event_type` | BMP event type |
| `router_id` | Reporting router ID |
| `router_ip` | Reporting router IP |
| `peer_ip` | BGP peer IP |
| `peer_asn` | BGP peer ASN (numeric) |
| `local_asn` | Local ASN (numeric) |
| `prefix` | Advertised/withdrawn prefix |
| `message` | Event message |
| `raw_data` | Raw event payload |
| `severity_id` | Numeric severity ID |

Sortable fields: `time` (aliases `event_timestamp`, `timestamp`), `created_at`,
`severity_id`.

`stats:"count() as <alias> [by <field>, ...]"` is supported on both CNPG and
StarRocks, grouping by `router_ip`, `peer_ip`, `peer_asn`, `local_asn`,
`router_id`, `event_type`, `severity_id`, or `prefix`. `bucket:` and
`rollup_stats:` are rejected.

### bmp_peer_sessions

If a saved query used `in:bgp_peers` for BMP session fields such as
`confidence` or `peer_distinguisher`, switch it to `in:bmp_peer_sessions`.
Filtering unified peers by `source:bmp` still returns the unified row format.

Current BGP peer session state projected from BMP into CNPG
(`platform.bmp_peer_sessions`). Requires `observability.events.view`. `time:`
filters `last_transition_at`. `bucket:` and `rollup_stats:` are rejected.

| Field | Description |
|-------|-------------|
| `id` | Session UUID |
| `router_ip` | Reporting router IP |
| `peer_type` | BMP peer type (numeric) |
| `peer_distinguisher` | VRF / route distinguisher |
| `peer_ip` | BGP peer IP |
| `peer_asn` | BGP peer ASN (numeric) |
| `peer_bgp_id` | Peer BGP router ID |
| `local_asn` | Local ASN (numeric) |
| `state` | Last reported session state (`up`, `down`) |
| `confidence` | Collector connection confidence (`live`, `unknown`) |
| `last_transition_at` | Last state transition time (naive UTC; default `time:` field) |
| `last_reason_code` | Last Peer Down reason code (numeric) |
| `last_reason` | Last Peer Down reason text |
| `connection_id` | Collector BMP connection identifier |
| `last_stream_seq` | Last applied JetStream sequence number (numeric) |
| `unknown_or_down_since` | Start of current `unknown` or `down` period (naive UTC) |
| `device_uid` | Joined inventory device UID |
| `interface_uid` | Joined inventory interface UID |
| `interface_join_status` | Join status (`matched`, `ambiguous`, `router_ambiguous`, `unmatched`) |
| `inserted_at` / `updated_at` | Record timestamps (naive UTC) |

Sortable fields: `last_transition_at` (alias `time`; default descending),
`unknown_or_down_since`, `router_ip`, `peer_ip`, `peer_asn`, `local_asn`,
`state`, `confidence`, `device_uid`, `updated_at`, `inserted_at` (all nulls
last, with `id ASC` tie-breaker).

`stats:` supports `count()` and `count(distinct <field>)` over `device_uid`
(`device_id`), `router_ip`, or `peer_ip`, optionally grouped by `confidence`,
`state`, `router_ip`, `peer_ip`, `peer_asn`, `local_asn`, `device_uid`, or
`interface_join_status`.

### horizon_outages

StarRocks-only (`serviceradar.horizon_outages`). Requires StarRocks enabled
(`:starrocks_required` when disabled) and `observability.events.view`. Canonical
name only (no aliases). Row listing only: `stats:`, `rollup_stats:`, `bucket:`,
and `other:true` are rejected. `time:` filters `time`.

| Field | Type / Operators | Description |
|-------|------------------|-------------|
| `outage_id` | text (`=`, `!=`, `%`, list) | Outage identifier |
| `status` | text (`=`, `!=`, `%`, list) | Outage status (e.g. `active`, `resolved`) |
| `severity` | text (`=`, `!=`, `%`, list) | Outage severity (e.g. `warning`, `major`) |
| `entity_type` | text (`=`, `!=`, `%`, list) | Affected entity type (e.g. `asn`, `prefix`) |
| `entity_key` | text (`=`, `!=`, `%`, list) | Affected entity key |
| `region` | text (`=`, `!=`, `%`, list) | Affected region |
| `covering_prefix` | text (`=`, `!=`, `%`, list) | Covering IP prefix |
| `origin_asn` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Affected origin ASN |
| `corroborating_pop_count` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Number of corroborating PoPs |
| `avg_forwarding_loss_pct` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Average forwarding loss percentage |
| `avg_synthetic_failure_pct` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Average synthetic failure percentage |

Sortable fields: `time` (default, descending), `severity`, `status`,
`corroborating_pop_count`, `avg_forwarding_loss_pct`. Unsupported sort fields
are rejected.

```text
in:horizon_outages status:active covering_prefix:198.51.100.0/24 origin_asn:64512 time:last_24h sort:time:desc limit:25
```

### horizon_bgp

StarRocks-only (`serviceradar.horizon_bgp_events`). Requires StarRocks enabled
(`:starrocks_required` when disabled) and `observability.events.view`. Canonical
name only (no aliases). Row listing only: `stats:`, `rollup_stats:`, `bucket:`,
and `other:true` are rejected. `time:` filters `time`.

| Field | Type / Operators | Description |
|-------|------------------|-------------|
| `event_id` | text (`=`, `!=`, `%`, list) | BGP event identifier |
| `kind` | text (`=`, `!=`, `%`, list) | Event kind (e.g. `hijack`, `watchlist`) |
| `level` | text (`=`, `!=`, `%`, list) | Severity level (e.g. `warning`, `critical`) |
| `prefix` | text (`=`, `!=`, `%`, list) | Observed or covering IP prefix |
| `origin_asn` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Origin ASN |
| `rpki_status` | text (`=`, `!=`, `%`, list) | RPKI validation status |
| `caida_leak_inference` | text (`=`, `!=`, `%`, list) | Route-leak inference classification |
| `watchlist_id` | text (`=`, `!=`, `%`, list) | Matching watchlist identifier |
| `client_label` | text (`=`, `!=`, `%`, list) | Watchlist label |
| `pathsense_score` | finite float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Horizon PathSense AS-path plausibility score |
| `pathsense_band` | text (`=`, `!=`, `%`, list) | Horizon PathSense plausibility band (e.g. `unusual`, `typical`, `reference`) |
| `pathsense_model_date` | text (`=`, `!=`, `%`, list) | Horizon PathSense model date, typically in `YYYYMMDD` form |

PathSense fields can be absent, including on older events. A zero score is a
recorded value. Score filters accept a single number. Ordered comparisons
(`<`, `<=`, `>`, `>=`) match only rows with a recorded score, whereas negated
equality (`!pathsense_score:0`) also matches rows with a missing score.

In scalar text patterns for this entity, `%` is a wildcard. Underscores and
backslashes match literally. For example, `client_label:%core_edge%` matches
labels containing `core_edge`, including case variants.

Sortable fields are `time` (default, descending), `kind`, `level`, `origin_asn`,
and `pathsense_score`. The engine appends descending `time` and `event_id` as
tie-breakers when those fields are absent from the ordering.

```text
in:horizon_bgp kind:(hijack,watchlist) prefix:198.51.100.0/24 origin_asn:64512 time:last_24h
```

### horizon_zombies

StarRocks-only (`serviceradar.horizon_bgp_zombies`). Requires StarRocks enabled
(`:starrocks_required` when disabled) and `observability.events.view`. Canonical
name only (no aliases). Row listing only: `stats:`, `rollup_stats:`, `bucket:`,
and `other:true` are rejected. `time:` filters `time`.

| Field | Type / Operators | Description |
|-------|------------------|-------------|
| `episode_id` | text (`=`, `!=`, `%`, list) | Zombie route episode identifier |
| `status` | text (`=`, `!=`, `%`, list) | Episode status (e.g. `active`, `resolved`) |
| `prefix` | text (`=`, `!=`, `%`, list) | Affected IP prefix |
| `origin_asn` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Origin ASN |
| `divergence_pct` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Peer divergence percentage |
| `is_beacon` | boolean (`=`, `!=`) | Whether the prefix is a beacon |

Sortable fields: `time` (default, descending), `status`, `divergence_pct`,
`first_seen_at`. Unsupported sort fields are rejected.

```text
in:horizon_zombies status:active is_beacon:false divergence_pct:>=25 time:last_24h
```

### horizon_paths

StarRocks-only (`serviceradar.horizon_path_hops`). Requires StarRocks enabled
(`:starrocks_required` when disabled) and `observability.traces.view`. Canonical
name only (no aliases). Row listing only: `stats:`, `rollup_stats:`, `bucket:`,
and `other:true` are rejected. `time:` filters `time`.

| Field | Type / Operators | Description |
|-------|------------------|-------------|
| `round_id` | text (`=`, `!=`, `%`, list) | Probe round identifier |
| `target_id` | text (`=`, `!=`, `%`, list) | Probe target identifier |
| `pop_id` | text (`=`, `!=`, `%`, list) | Vantage PoP identifier |
| `hop_ttl` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Hop TTL position |
| `hop_ip` | text (`=`, `!=`, `%`, list) | Hop IP address |
| `router_alias_id` | text (`=`, `!=`, `%`, list) | Resolved router alias identifier |
| `asn` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Hop ASN |
| `as_org` | text (`=`, `!=`, `%`, list) | Hop AS organization |
| `is_cloud` | boolean (`=`, `!=`) | Whether the hop is in a cloud network |
| `cloud_provider` | text (`=`, `!=`, `%`, list) | Cloud provider name |
| `cloud_region` | text (`=`, `!=`, `%`, list) | Cloud region |
| `forwarding_loss_pct` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Forwarding loss percentage |
| `avg_rtt_ms` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Average round-trip time in ms |
| `mtu_blackhole_detected` | boolean (`=`, `!=`) | Whether an MTU blackhole was detected |

Sortable fields: `time` (default, descending), `hop_ttl`, `forwarding_loss_pct`,
`avg_rtt_ms`. Unsupported sort fields are rejected.

```text
in:horizon_paths target_id:tgt-1 pop_id:pop-a mtu_blackhole_detected:false time:last_24h sort:hop_ttl:asc
```

### horizon_isp_accountability

StarRocks-only (`serviceradar.horizon_isp_accountability_mv`, a day-partitioned
async materialized view refreshed every 1 minute from `horizon_path_hops` with
hourly per-ASN counts from `horizon_outages`, `horizon_bgp_events`, and
`horizon_bgp_zombies`). Requires StarRocks enabled (`:starrocks_required` when
disabled) and `observability.events.view`. Canonical name only (no aliases). Row
listing only: `stats:`, `rollup_stats:`, `bucket:`, and `other:true` are
rejected. `time:` filters `bucket_hour` and emits matching `day` partition
bounds for StarRocks partition pruning.

| Field | Type / Operators | Description |
|-------|------------------|-------------|
| `asn` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Hop ASN (`0` when unassigned) |
| `as_org` | text (`=`, `!=`, `%`, list) | Hop AS organization (`""` when unassigned) |
| `target_id` | text (`=`, `!=`, `%`, list) | Probe target identifier |
| `forwarding_loss_pct` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Hourly average forwarding loss percentage |
| `avg_rtt_ms` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Hourly average round-trip time in ms |
| `max_rtt_ms` | float (`=`, `!=`, `>`, `>=`, `<`, `<=`) | Hourly maximum round-trip time in ms |
| `mtu_blackhole_count` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Hop samples with an MTU blackhole detected |
| `min_effective_mtu` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Minimum positive effective path MTU observed in the hour |
| `active_outage_count` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Distinct active (non-resolved/non-cleared) outages for the ASN in the hour |
| `bgp_anomaly_count` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Distinct BGP events for the ASN in the hour |
| `bgp_zombie_count` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Distinct active (non-resolved/non-cleared) BGP zombie episodes for the ASN in the hour |
| `first_blame_tier` | text (`=`, `!=`, `%`, list) | Precedence-ranked blame tier (`bgp_hijack`, `bgp_route_leak`, `bgp_anomaly`, `bgp_zombie`, `active_outage`, `pmtud_blackhole`, `customer_lan`, `isp_transit`, `healthy`) |
| `sample_count` | integer (`=`, `!=`, `>`, `>=`, `<`, `<=`, list) | Hop sample count in the hourly rollup |

Sortable fields: `bucket_hour` (default, descending; `time` aliases
`bucket_hour`), `day`, `asn`, `as_org`, `target_id`, `forwarding_loss_pct`,
`avg_rtt_ms`, `max_rtt_ms`, `mtu_blackhole_count`, `min_effective_mtu`,
`active_outage_count`, `bgp_anomaly_count`, `bgp_zombie_count`,
`first_blame_tier`, `sample_count`. Unsupported sort fields are rejected.

```text
in:horizon_isp_accountability asn:64512 target_id:tgt-1 first_blame_tier:isp_transit time:last_24h sort:forwarding_loss_pct:desc limit:25
```

### alerts

| Field | Description |
|-------|-------------|
| `id` | Alert identifier |
| `title` | Alert title |
| `description` | Alert description |
| `severity` | Alert severity |
| `status` | Alert status |
| `source_type` | Source type |
| `source_id` | Source identifier |
| `device_uid` | Associated device |
| `agent_uid` | Associated agent |
| `event_id` | Direct triggering event UUID. Use scalar `=` or `!=`, or match any of 1 to 20 UUIDs with `event_id:(uuid1,uuid2)`. Scalar `!=` keeps alerts with no `event_id`. Negated lists are unsupported. |
| `metric_name` | Metric that triggered the alert |
| `comparison` | Comparison operator used |
| `acknowledged_by` | Who acknowledged the alert |
| `resolved_by` | Who resolved the alert |
| `escalation_reason` | Escalation reason |

Sort alerts by `triggered_at` (alias `timestamp`), `resolved_at`, `severity`, `status`,
or `title`. `time:` on alerts means the time an alert was raised (`triggered_at`), so
`time:last_7d` leaves out an alert that was raised ten days ago and resolved today.

`sort:severity` follows how severe an alert is, not the text. `desc` puts the worst
first: `emergency`, `critical`, `warning`, `info`, then any other value. That is also
the order when no direction is written. `asc` is the reverse, so `info` comes before
`emergency`.

`sort:resolved_at` puts alerts without a resolved time last in both directions.

To break ties by descending alert ID, use exactly one of these. Other sort
combinations ignore `id`:

- `sort:triggered_at:desc,id:desc`
- `sort:timestamp:desc,id:desc`
- `sort:resolved_at:desc,triggered_at:desc,id:desc`

`stats:` supports `count()` and `count(distinct device_uid)`, either ungrouped
or grouped by `severity`, `status`, `source_type`, `device_uid`, `agent_uid`,
`metric_name`, `escalation_level`, or `tags.site` (joined from inventory).

### cpu_metrics

| Field | Description |
|-------|-------------|
| `gateway_id` | Associated gateway ID |
| `agent_id` | Associated agent ID |
| `host_id` | Host identifier |
| `device_id` | Device identifier |
| `partition` | Partition identifier |
| `cluster` | Cluster name |
| `label` | Label |
| `core_id` | CPU core identifier |
| `usage_percent` | CPU usage percentage |
| `frequency_hz` | CPU frequency in Hz |

Sortable fields: `timestamp`, `usage_percent`, `gateway_id`, `device_id`,
`host_id`, `partition`, `core_id`.

### memory_metrics

| Field | Description |
|-------|-------------|
| `gateway_id` | Associated gateway ID |
| `agent_id` | Associated agent ID |
| `host_id` | Host identifier |
| `device_id` | Device identifier |
| `partition` | Partition identifier |
| `usage_percent` | Memory usage percentage |
| `total_bytes` | Total memory in bytes |
| `used_bytes` | Used memory in bytes |
| `available_bytes` | Available memory in bytes |
| `buffered_bytes` | Memory used for kernel buffers |
| `cached_bytes` | Memory used for the page cache |
| `free_bytes` | Unused physical memory |
| `swap_used_bytes` | Swap space in use, when reported |
| `swap_total_bytes` | Total swap capacity, when reported |

Sortable fields: `timestamp`, `usage_percent`, `gateway_id`, `device_id`,
`host_id`.

### disk_metrics

| Field | Description |
|-------|-------------|
| `gateway_id` | Associated gateway ID |
| `agent_id` | Associated agent ID |
| `host_id` | Host identifier |
| `device_id` | Device identifier |
| `partition` | Partition identifier |
| `mount_point` | Filesystem mount point |
| `device_name` | Device name |
| `usage_percent` | Disk usage percentage |
| `total_bytes` | Total disk space in bytes |
| `used_bytes` | Used disk space in bytes |
| `available_bytes` | Available disk space in bytes |

Sortable fields: `timestamp`, `usage_percent`, `gateway_id`, `device_id`,
`host_id`, `mount_point`.

### process_metrics

| Field | Description |
|-------|-------------|
| `gateway_id` | Associated gateway ID |
| `agent_id` | Associated agent ID |
| `host_id` | Host identifier |
| `device_id` | Device identifier |
| `partition` | Partition identifier |
| `pid` | Process ID |
| `name` | Process name |
| `status` | Process status |
| `start_time` | Process start time |
| `cpu_usage` | Process CPU usage |
| `memory_usage` | Process memory usage |

Sortable fields: `timestamp`, `cpu_usage`, `memory_usage`, `pid`, `name`.

### timeseries_metrics

`in:timeseries_metrics`, `in:netperf` and ordinary `in:snmp_metrics` queries
share the fields and sort options below. Adding either `base_oid` or
`oid_index` to `in:snmp_metrics` selects [exact SNMP history](#exact-snmp-history).

| Field | Description |
|-------|-------------|
| `gateway_id` | Associated gateway ID |
| `agent_id` | Associated agent ID |
| `metric_name` | Name of the metric |
| `metric_type` | Type of metric |
| `device_id` | Device identifier |
| `target_device_ip` | Target device IP address |
| `partition` | Partition identifier |
| `if_index` | Interface index |
| `value` | Metric value |

Sortable fields: `timestamp`, `gateway_id`, `metric_name`, `metric_type`,
`device_id`, `value`.

### Exact SNMP history

Specify the device once with either `device_id` or its alias `uid`. Use
numeric OIDs with or without a leading dot in `base_oid`.

- For a WALK, set `base_oid` to the column OID and `oid_index` to the
  complete numeric row suffix without a leading dot.
- For a GET, set `base_oid` to the full instance OID, including the scalar
  `.0` or a non-zero instance suffix, and pass `oid_index:""`. Older samples
  with no stored index match a GET only when the full instance OID matches.

```text
in:snmp_metrics device_id:"sr:sample" base_oid:1.3.6.1.4.1.32473.1.7 oid_index:"4.2" time:[2025-02-01T00:00:00Z,2025-02-02T00:00:00Z]
in:snmp_metrics uid:"sr:sample" base_oid:1.3.6.1.4.1.32473.2.0 oid_index:"" time:last_24h
```

The first query excludes row `4.20` and rows from other columns with the
same index. The response preserves the stored `oid`, including any leading
dot, and returns `base_oid` without that dot. It includes `device_id`,
`oid_index`, `timestamp`, `metric_name`, `value`, `unit`, `data_type` and
`snmp_profile_id`. Missing type and profile metadata appear as null.

Each selector requires one exact value. Supplying both `device_id` and
`uid`, repeating a selector, leaving `oid_index:` unquoted and empty, or
adding extra filters is invalid. Exact history returns raw samples only.
It rejects aggregations and downsampling. For interface queries, use
`if_index` without the OID selectors.

The time window includes the start and excludes the end (`[start, end)`).
It defaults to the last hour. Samples appear newest first. You can specify
one `sort:` or `order:` clause on `timestamp` (`sort:timestamp:asc`,
`sort:timestamp:desc`, or `sort:timestamp`). Ties sort by `gateway_id` and
then `series_key`, both ascending.

Use `limit:` to set the page size and an absolute `time:[start,end]` window
when paging. Cursors use row offsets, and relative or default windows move
with each request. Pages stay stable only while the matching rows remain
unchanged.

### gnmi_metrics

`in:gnmi_metrics` (aliases `in:gnmi_metric`, `in:gnmi`, or equivalent
`in:timeseries_metrics metric_type:gnmi`) queries gNMI streaming metrics
persisted in `timeseries_metrics` with `metric_type = "gnmi"`. The entity and
both aliases read from StarRocks when enabled and from CNPG otherwise.

| Field | Description |
|-------|-------------|
| `device_id` | Canonical device identifier |
| `interface` | Verbatim interface or component key (preserves slashes such as `Ethernet1/1` or `port/1`) |
| `metric_name` | Metric name (for example `gnmi.interface.in_octets`, `gnmi.qos.ecn_marked`, `gnmi.transceiver.rx_power`) |
| `metric_type` | Always `gnmi` for `in:gnmi_metrics` |
| `partition` | Partition identifier |
| `collector_id` | Enrolling gNMI collector component identifier |
| `value` | Numeric metric value |

Supports `bucket:` downsampling (`agg:avg`, `min`, `max`, `sum`, `count`, `rate`,
`rate_sum`, `last`). For cumulative `uint64` counters (`metric_type = "gnmi"`),
`rate` and `rate_sum` use positive elapsed device time. Interface octet
counters yield bits per second. Error, discard, and QoS event counters yield
counts per second. Rates are `NULL` when `value < previous_value` (counter
reset) or across staleness gaps, reconnect markers, or `series_key` switches.

```srql
in:gnmi_metrics device_id:"sr:synthetic-router-01" interface:"Ethernet1/1" metric_name:"gnmi.interface.in_octets" time:last_1h bucket:1m agg:rate
in:gnmi_metrics metric_name:(gnmi.qos.ecn_marked,gnmi.qos.pfc_rx) time:last_30m bucket:1m agg:rate series:interface
```

See [gNMI Streaming Telemetry](./gnmi.md) for metric namespaces and OCSF event
classes (`1008`, `4001`, `6007` queried via `in:events`).

### timeseries_metric_disk_hourly

`in:timeseries_metric_disk_hourly` reads the hourly continuous aggregate of
`sysmon.disk` gauges. Each row is one (device, series, mount point) bucket, so
a filling data volume is not averaged into its host's other filesystems. Rows
are kept for the configured retention (default 395 days; operator-configurable via `core.observabilityRetention.hourlyRollupDays`); `time:` bounds match whole hourly buckets. The entity
returns rows only: `stats:`, `bucket:` and `agg:` are rejected.

| Field | Description |
|-------|-------------|
| `device_id` | Device identifier |
| `metric_type` | Metric type (`sysmon.disk`) |
| `metric_name` | Metric name, e.g. `disk.used_percent` |
| `series_key` | Canonical series key of the rolled-up samples |
| `mount_point` | Filesystem mount point from the sample tags |
| `avg_value` | Hourly mean of the gauge |
| `min_value` | Hourly minimum |
| `max_value` | Hourly maximum |
| `sample_count` | Samples in the bucket |

Sortable fields: `bucket` (also `timestamp`), `device_id`, `metric_type`,
`metric_name`, `series_key`, `mount_point`, `avg_value`, `min_value`,
`max_value`, `sample_count`. Default order is `bucket` descending.

```text
in:timeseries_metric_disk_hourly metric_name:"disk.used_percent" device_id:"sr:host01" time:last_30d sort:bucket:asc
```

### otel_metrics

| Field | Aliases | Description |
|-------|---------|-------------|
| `trace_id` | | OpenTelemetry trace ID |
| `span_id` | | Span identifier |
| `service_name` | `service` | Emitting service |
| `span_name` | | Span name |
| `span_kind` | | Span kind |
| `metric_type` | `type` | Metric type |
| `component` | | Component name |
| `level` | | Level |
| `http_method` | | HTTP method |
| `http_route` | | HTTP route |
| `http_status_code` | | HTTP status code |
| `grpc_service` | | gRPC service name |
| `grpc_method` | | gRPC method name |
| `grpc_status_code` | | Canonical gRPC status name when known, original value for unrecognized codes, or null if absent |
| `is_slow` | | Slow-request flag (`true`/`false`) |

Use `in:otel_metrics grpc_status_code:UNAVAILABLE` to find slow calls that
reported either `14` or `UNAVAILABLE`. The collector normalizes new samples
only. Older rows may still contain numeric strings or lack a status.

Sortable fields: `timestamp`, `service_name` / `service`, `metric_type` / `type`,
`duration_ms`.

### traces

| Field | Aliases | Description |
|-------|---------|-------------|
| `trace_id` | | OpenTelemetry trace ID |
| `span_id` | | Span identifier |
| `parent_span_id` | | Parent span identifier |
| `service_name` | | Emitting service |
| `service_version` | | Service version |
| `service_instance` | | Service instance identifier |
| `scope_name` | | Instrumentation scope name |
| `scope_version` | | Instrumentation scope version |
| `name` | `span_name` | Span name |
| `status_message` | | Status message |
| `status_code` | | Numeric status code |
| `kind` | `span_kind` | Span kind (integer) |

Sortable fields: `timestamp`, `start_time_unix_nano`, `end_time_unix_nano`,
`service_name`.

### otel_trace_summaries

On the [partitioned StarRocks trace layout](./otel.md#storage-model), listed
rows include their fixed UTC partition `day`. Time-bounded listings and
`stats:` queries prune summary partitions using the writer's late-span
horizon, so a summary from the previous day can still match by its newest
span's timestamp.

`service_name` matches a trace when any participating span (`service_set`) has that
service, not only the root span. Use an exact name (`service_name:checkout`) or a list
(`service_name:(checkout,cart)`); `!service_name:` also matches traces with no recorded
service set. `%` wildcards are rejected on this field; use `root_service_name` for pattern
matches.

On both CNPG and StarRocks, `stats:` supports `count()`, `p95(duration_ms)`,
`p99(duration_ms)`, and conditional `sum(if(...))` aggregates, optionally
grouped by `root_service_name` and/or `root_span_name`. Use `min_count:<n>` (or
`min_count:>=<n>`) with grouped `stats:` to filter out low-volume groups
(`HAVING COUNT(*) >= n`).

### otel_services

`in:otel_services` reads the service catalog that EventWriter maintains from persisted
logs, traces and metrics. It is best-effort and throttled, and entries expire after 30
days without activity. The daily prune also removes any entry whose name is a bare
timestamp. The catalog is CNPG state in every storage mode.

| Field | Description |
|-------|-------------|
| `service_name` | Service name; supports `%` wildcards |
| `signal` | `logs`, `traces` or `metrics`; a list is allowed, a repeated or negated `signal:` is rejected |

Rows carry `signals` and per-signal last-seen timestamps (`logs_last_seen`,
`traces_last_seen`, `metrics_last_seen`) plus `last_seen`. All of them are derived only
from the signals the caller may view: without `signal:` the query covers every permitted
signal, and requesting a signal the caller cannot view is forbidden (403). Sortable
fields: `service_name`, `last_seen` (default, descending). The default limit is 50 and the
maximum is 500. `stats:"count() as total"` is the only aggregation.

```text
in:otel_services signal:traces service_name:%pay% sort:last_seen:desc limit:50
```

### websites

| Field | Aliases | Description |
|-------|---------|-------------|
| `id` | | Web property UUID |
| `name` | | Display name |
| `canonical_origin` | `origin` | Canonical origin URL |
| `environment` | `env` | `production`, `staging`, `development` or `internal` |
| `edge_provider` | `provider` | `akamai`, `cloudflare`, `fastly`, `cloudfront`, `envoy_gateway` or `direct` |
| `tls_issuer` | | Observed certificate issuer |
| `rum_enabled` / `anonymize_client_ip` | | Booleans |
| `allowed_origins` | `allowed_origin` | Array; matches any element |
| `observed_vips` | `vip` | Array of observed VIP addresses; matches any element |
| `tag` / `tags.<key>` | `tags` | Tag key presence, or the value of one tag key |
| `tls_not_after` / `last_posture_checked_at` / `created_at` | | Timestamps |
| `updated_at` | `time` | Last update (default `time:` field) |

Sortable fields: `name` (default, ascending), `canonical_origin`, `environment`,
`edge_provider`, `rum_enabled`, `tls_not_after`, `last_posture_checked_at`,
`created_at`, `updated_at`.

```text
in:websites edge_provider:akamai rum_enabled:true sort:name:asc
```

### rum

`in:rum` returns one row per Boomerang beacon. The filter, sort and `stats:`
vocabulary is the same on CNPG and StarRocks.

| Field | Description |
|-------|-------------|
| `web_property_id`, `beacon_id`, `canonical_origin`, `environment` | Beacon identity and owning web property |
| `url`, `host`, `path`, `metric_path`, `referrer`, `page_group`, `initiator` | Page context; `metric_path` is the normalized path used for grouping |
| `trace_id`, `span_id`, `session_id` | Correlation identifiers |
| `device_type`, `browser`, `os` | Client classification |
| `cdn_provider`, `cdn_cache_status`, `cdn_pop` | CDN enrichment (Akamai `Server-Timing`) |
| `client_ip`, `country`, `region`, `city`, `as_org`, `prefix_tag` | Client network and geo enrichment |
| `has_error`, `client_ip_anonymized` | Booleans |
| `lcp_ms`, `inp_ms`, `cls`, `fcp_ms`, `ttfb_ms`, `page_load_ms`, `dns_ms`, `connect_ms`, `tls_ms`, `dom_ready_ms`, `cdn_edge_rtt_ms`, `cdn_origin_rtt_ms` | Timings; support numeric comparisons |
| `rage_clicks`, `js_errors`, `http_status`, `asn` | Integer counters; support numeric comparisons |
| `observed_at` | Beacon time (`time:` field; aliases `time`, `timestamp`) |

Sortable fields: `observed_at` (default, descending), `created_at`, the Core Web
Vitals and timing fields, `http_status`, `js_errors`, `rage_clicks`,
`cdn_edge_rtt_ms` and `cdn_origin_rtt_ms`. `stats:` accepts `count()`, `sum`,
`avg`, `min`, `max` and `p75` over the timing and counter fields (plus
`has_error`), grouped by page, client, CDN or geo fields or by
`time:<duration>`. `bucket:`, `rollup_stats:` and `other:true` are refused.

```text
in:rum time:last_24h stats:"p75(lcp_ms) as p75_lcp by metric_path"
```

### endpoint_packages

| Field | Aliases | Description |
|-------|---------|-------------|
| `device_uid` | `device_id` | Host that has the package |
| `name` | `package` | Package name |
| `version` | | Installed version |
| `package_manager` | `manager` | Package manager (`dpkg`, `rpm`, ...) |
| `purl_canonical` | `canonical_purl`, `purl` | Canonical PURL |
| `cpe` | `cpes` | Installed CPE array overlap (not NVD version matching) |
| `cve` | `cve_id` | Package has an active, confirmed, affected assessment for this CVE on the same device (EXISTS) |
| `kev` | | Package has an active, confirmed, affected KEV assessment on the same device |
| `current` | | Current inventory row (`true`/`false`) |

`rollup_stats:current_counts` and `rollup_stats:current_cpe_counts` read
maintained count tables, not ad hoc `GROUP BY`.

### endpoint_vulnerability_assessments

| Field | Aliases | Description |
|-------|---------|-------------|
| `device_uid` | `device_id` | Assessed device |
| `cve` | `cve_id` | Assessed CVE |
| `status` | | `active` or `resolved` lifecycle state |
| `assessment` | | `confirmed` or `candidate` |
| `disposition` | | `affected`, `fixed`, `not_affected`, `under_investigation`, or `unknown` |
| `authority` / `freshness` | | Applicability authority and evidence freshness |
| `authority_generation` / `authority_as_of` | | Authority audit generation and RFC 3339 as-of time; both support scalar comparisons |
| `applicability_reason` | | Explanation for the current decision |
| `package_name` / `installed_version` | | Assessed package and installed version |
| `package_identity_key` / `source_scope` | | Stable logical package identity and observation scope |
| `package_namespace` / `package_release` | `namespace`, `release`, `distro` | Provider namespace and release scope |
| `package_purl` | `purl`, `purl_canonical` | Canonical package URL captured by the assessment |
| `fixed_version` | | Provider fixed boundary when known |
| `kev` | | KEV overlay |
| `exploit_available` | | Exploit flag |
| `cvss_score` / `severity` | | Aggregated advisory priority |
| `epss_score` / `due_date` / `ransomware_use` | | Lifted from assessment metadata |
| `last_seen_at` | `last_seen`, `time` | When the assessment was last confirmed (sort and `time:`). For an active assessment, the later of its last change and its device's latest vulnerability evaluation; for an assessment the latest check stopped producing (unconfirmed or resolved), its own time or the last confirmation recorded when it stopped being produced |
| `last_changed_at` | `last_changed` | When the assessment row was last written: created, changed, resolved, or marked unconfirmed (sort only) |

Row browsing returns confirmed, candidate, and resolved assessments unless
explicitly filtered; it has no implicit active-only predicate. An unqualified
assessment `stats:count()` counts those persisted audit/state rows and is not an
exposure count. A row or count is actionable only when `status:active`,
`assessment:confirmed`, and `disposition:affected` all hold. `time:` filters
`last_seen_at`. Core rewrites an assessment only when its content
changes and records one evaluation time per device per check, so an unchanged
active assessment still reports the check that last confirmed it. An active
assessment the latest run did not produce again but could not resolve (for
example, it is waiting for a complete inventory scan) keeps its own time.
Default sort puts actionable rows first, then KEV, exploit, CVSS, and last
seen. `stats:` supports `count()`, `count(distinct cve_id)` (`cve`), and
`count(distinct device_uid)` (`device_id`), optionally grouped by `severity`,
`kev`, `exploit_available`, `provider`, `feed_key`, `cve_id` (`cve`),
`device_uid` (`device_id`), `status`, `assessment`, `disposition`, `freshness`,
`authority`, `source_scope`, `package_release` (`release`, `distro`),
`package_name` (`name`), or `fixed_version`.

## Error handling

| Message | Cause / fix |
|---------|-------------|
| `queries must include an in:<entity> token` | Add an `in:<entity>` selector. |
| `unsupported entity '<x>'` | The entity name is not recognized. See [Queryable entities](#queryable-entities). |
| `unsupported filter field` | The field is not valid for the chosen entity. Check [Filterable fields by entity](#filterable-fields-by-entity). |
| `unsupported sort field` | The sort field is not valid for the chosen entity. Check the entity's sortable fields under [Filterable fields by entity](#filterable-fields-by-entity). |
| `unsupported time token` / `invalid time literal` | The `time:` value is malformed. Use `last_<n><unit>`, `today`/`yesterday`, or `[start,end]`. |
| `time range cannot exceed <N> days` | Narrow the window to that entity's cap: 90 days for most queries, 395 for aggregated metric queries, 400 for `in:sweep_coverage`. |
| `invalid limit` / `limit must be a positive integer` | `limit:` requires a positive integer. |
| `expected scalar value` / `expected list value` | Operator/value mismatch -- e.g. a list value where a scalar is expected. |
| `InvalidRequest` on `in:composite_results stats:` | Unsupported aggregation (only `count()`) or group field. See [Composite-result stats](#composite-result-stats). |

## See also

- [SRQL Tutorial](./srql-tutorial.md) -- step-by-step introduction for new users.
- [SRQL Cookbook](./srql-cookbook.md) -- task-oriented copy-paste recipes.
- [Threat Investigation](./threat-investigation.md) -- CVE, CPE, KEV, and
  vulnerability assessment queries.

## Agent extension fleet queries

Native add-ons and WASM plugins have separate entities. `addon_fleet` (alias
`addon_fleets`) requires `devices.view`; `plugin_fleet` (alias `plugin_fleets`)
requires `plugins.view`. Both execute scoped Ash reads. Translation returns a
validated `read_model` plan with empty SQL; execute it through web-ng's query
API, which also supports Arrow responses and signed cursor pagination. Direct
execution through the standalone Rust query engine rejects fleet queries.

```srql
in:addon_fleet addon_id:example-collector assigned:true sort:agent_uid:asc
in:addon_fleet addon_id:example-collector category:action_required
in:addon_fleet addon_id:example-collector stale:true
in:addon_fleet addon_id:example-collector version_drift:true
in:plugin_fleet plugin_id:example-check enabled:true sort:partition_id:asc
in:plugin_fleet plugin_id:example-check category:action_required
in:plugin_fleet plugin_id:example-check partition_id:partition-a stale:true
```

Native fleet rows reuse the native fleet UI's health classification and include
assigned package/version, observed state/version, active flag, degradation
reason, report/health/scan timestamps, evidence age, rollout state, and reason
code. Disabled native assignments are history, so a runtime without an enabled
assignment has `assigned:false`. `addon_statuses` / `addon_status` retain their
existing status-only behavior and newest-report ordering.

WASM fleet rows include partition, agent, plugin, package/version, assignment
source/policy, enabled state, cadence, latest runtime evidence, and the reported
`result_status` (`OK`, `WARNING`, `CRITICAL`, or `UNKNOWN`). One agent has one
row per owner of a plugin: the newest enabled assignment of each credential
rule, and one row for the shared manual or other non-rule owner when that
assignment is enabled. An otherwise healthy
runtime with a fresh warning requires action even when it reports availability.
The join matches both partition and agent; legacy name-only evidence is used
only for an unambiguous plugin name. Disabled assignments remain visible as
`expected_inactive`, and identified runtimes without an assignment are
`observed_only`. An enabled assignment whose package submits no scheduled
results (an `action-only:v1` package without `action-result-ingest:v1`) is
`expected_inactive` with reason `runtime_results_not_expected`: the agent gives
it no periodic runner, so older evidence is not a failing runtime. Assignment
placeholders appear as `pending` or `ready`, with no result timestamp or
inferred availability. They are never reported results.

`stale` compares native evidence age with the configured add-on freshness
threshold (180 seconds by default). WASM evidence is stale after the greater of
180 seconds and three assignment intervals, using a 60-second interval for
observed-only rows. `stale` describes evidence age independently of health
category: package and rollout problems, disabled assignments, and observed-only
runtimes can take classification precedence over stale evidence. Missing evidence has null
timestamps and age and `stale:false`; it is not a fresh success. `time:` filters
the last reported observation, excluding missing evidence. Omit `time:` when
investigating assignments that have not reported.

For WASM results, `reported_at` uses the logical observation timestamp resolved
by the existing plugin state contract, with the stored observation timestamp as
its fallback. Reported-result markers must authenticate the snapshot identity,
payload, and physical timestamp. Freshness and timestamp filters use the
resolved observation time.

`version_drift` is null unless both desired and observed versions are known.
WASM results do not currently carry a host-authored version; an explicitly
reported `package_version` is shown when present, without inferring it from the
assignment. `assignment_drift` compares a reported assignment ID with the
current assignment. It is null when either ID is unknown; a known mismatch is
drift. Evidence selection follows the
[per-assignment service identity contract](./wasm-plugins.md).
Otherwise healthy WASM results with known drift require action.

`last_success_at` and `last_failure_at` describe availability of the latest WASM
result: `available:true` sets the former and `available:false` sets the latter.
A warning can therefore have `last_success_at` set and category
`action_required`. These fields do not scan historical telemetry.
`last_error` is the standardized `plugin_result_unavailable` code for a failed
latest result. Raw messages, result details, assignment params, permissions and
resource overrides, and host-only credential material are excluded.

Fleet queries support equality, negation, list membership, text wildcards,
numeric/timestamp comparisons, sorting, limits, and cursors. Null sort values
come last; identity fields break ties for stable pagination. Stats, rollups,
and downsampling fail explicitly.

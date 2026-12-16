# SRQL grammar (for MCP agents)

SRQL is ServiceRadar's read-only query language. It is **not SQL, not JSON,
and not a REST filter**. Tokens are whitespace-separated `key:value` pairs.

This page is the grammar. Entity **fields** live in `get_srql_catalog`.
Copy-paste recipes live at `serviceradar://srql/cookbook`. Entity ids live at
`serviceradar://srql/entities`.

## Workflow

1. Read this grammar if you have not already.
2. Read `serviceradar://srql/entities` and pick one `in:` id.
3. Call `get_srql_catalog` with `entity` set to that id (the unfiltered catalog
   is ~50 entities — do not dump it unless you truly need every field).
4. Call `execute_srql` with a complete query string.
5. If `pagination.next_cursor` is present, repeat the same query and limit
   with that value in the tool's separate `cursor` argument. Stop when no
   next cursor is returned. Keep the cursor out of the query text.

## Shape

```
in:<entity> [field:value ...] [time:<window>] [sort:<field>[:asc|:desc]] [limit:<n>] [stats:<expr>] [bucket:<duration>]
```

Every query **must** include exactly one `in:<entity>` token. Tokens may appear
in any order. AND is implicit: listing two filters means both must match.

```
in:devices hostname:%core% vendor_name:Cisco time:last_7d sort:last_seen:desc limit:20
```

## Operators (inferred from the value)

| You write | Meaning |
|-----------|---------|
| `field:value` | equals |
| `!field:value` | not equals (bang is on the **key**) |
| `field:%text%` | contains (case-insensitive) |
| `!field:%text%` | does not contain |
| `field:(a,b,c)` | one of (OR on **this field only**) |
| `!field:(a,b,c)` | none of |
| `field:>n` `field:>=n` `field:<n` `field:<=n` | numeric compare |

There is **no** cross-field `OR`. Do not write `(dst_port:22 OR src_port:22)` —
that tokenizes as one broken `key:value` and returns empty or invalid. Use the
bidirectional helpers below, or two queries.

`key:!value` is invalid. Negation is `!key:value`.

Quote values that contain spaces: `vendor_name:"Axis Communications"`. Single
quotes, double quotes, and backticks are accepted. Keys are case-insensitive.

## Wildcards

`%` is the only wildcard (any run of characters). No `%` means exact match.

```
in:devices hostname:router-%
in:devices hostname:%.lab
in:devices hostname:%core%
```

Do not wrap IP addresses in `%` unless you intend a substring match
(`%10.0.0.1%` also matches `110.0.0.1`). Prefer CIDR helpers for networks.

## Time

`time:` (alias `timeFrame:`). Relative: `time:last_30m`, `last_24h`, `last_7d`,
`last_1y`. Units: `m`, `h`, `d`, `y`. Shortcuts: `time:today`, `time:yesterday`.
Absolute: `time:[2026-01-01T00:00:00Z,2026-01-02T00:00:00Z]` (RFC 3339; a blank
side is open-ended). Most queries cap at 90 days.

On inventory (`in:devices`), `time:` still means last-seen, not first-seen.
Use `first_seen:last_30d` for newly discovered devices.

## Sort and limit

- `sort:<field>[:asc|:desc]` — default direction is `desc`. Multiple keys:
  `sort:time:desc,bytes_total`. `order:` is an alias.
- `limit:<n>` — positive integer; the engine enforces a maximum.

## Lists, ranges, IPs

- List OR: `severity_text:(error,warn)` or `dst_port:(443,8443)`. Max 200 values.
- Numeric range: repeat the field, `usage_percent:>80 usage_percent:<95`.
- Device IP: `ip:10.20.0.10`, `ip:10.20.0.0/16`, or `ip:10.20.0.10-10.20.0.50`.
- Array containment (devices): `discovery_sources:(armis)`.

## Bidirectional flow helpers

On `in:flows` and `in:attributed_flows`:

- `ip:` / `endpoint_ip:` — either endpoint IP
- `port:` / `endpoint_port:` — either endpoint port
- `cidr:` — either endpoint in a CIDR
- `tag:` — either side prefix tag; `src_tag:` / `dst_tag:` are directional

Prefer these over inventing `(src_* OR dst_*)`.

## Aggregation (`stats:`)

```
stats:<function>(<field>) as <alias> [by <field>]
```

Functions: `count`, `sum`, `avg`, `min`, `max`. `count()` takes no field.
Quote when the expression has spaces:
`stats:"count() as total, avg(value) as average"`.

```
in:devices stats:count() as total by type
in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_24h stats:avg(value) as avg_cpu by metric_name
in:flows time:last_1h stats:sum(bytes_total) as bytes by src_ip sort:bytes:desc
```

Device group-by also accepts `tags.<key>` and `metadata.<key>`. Grouped device
queries default to 20 rows and cap at 100 — set `limit:` when the dimension is
large. Missing JSON keys count as `Unknown`.

## Downsampling (`bucket:`)

For time-series charts:

- `bucket:5m` (suffixes `s|m|h|d`)
- `agg:avg|min|max|sum|count|rate|rate_sum|last` (`latest` aliases `last`; `avg` is the default)
- `value_field:<numeric field>`
- `series:<field>` splits one series per distinct value

```
in:flows time:last_6h bucket:5m agg:sum value_field:bytes_total
```

## Horizon telemetry

`in:horizon_outages`, `in:horizon_bgp`, `in:horizon_zombies`,
`in:horizon_paths`, and `in:horizon_isp_accountability` are StarRocks-backed
row-query entities. They support `time:`, equality/list/numeric/boolean filters,
`sort:`, and `limit:`, and **reject** `stats:` and `bucket:`. Use
`get_srql_catalog` with `entity` for exact filter fields and
`serviceradar://srql/cookbook` for recipes.

## Common mistakes

- SQL (`SELECT ... WHERE ...`) — rejected.
- JSON filter objects — rejected.
- Missing `in:` — `queries must include an in:<entity> token`.
- Cross-field `OR` / parentheses groups — invalid.
- Inventing field names — call `get_srql_catalog` with `entity`.
- Passing SRQL in `get_device` `uid` — uid is a bound identifier, not SRQL.
- `/api/mcp` — that path is gone. Tools are `execute_srql` on this server.

`list_devices`, `get_device`, `horizon_intel_lookup`, and `topology_blast_radius`
are bound-identifier shortcuts. Logs, events, flows, metrics, Horizon telemetry,
and everything else go through `execute_srql`.

## Optional cases and recommendations

Check the caller's entity index and `get_srql_catalog` first. For these
entities, use the entity's own `control_tokens`, `operators` and
`field_operators`. Only `fields.filter` accepts predicates. The
`result_fields` list includes output-only columns. Each filter may appear
once. Use exact values except for numeric comparisons on confidence (0 to 1).
When offered, source_kind and source_id match source references.

Latest visible results use the newest revision of each record. Lists and
history default to 24 hours. Exact latest id or case_id lookups omit that
default. Explicit windows span at most 30 days. Only when history is enabled,
use `history:true` with one exact `case_id` and optionally a positive
`revision`. Only latest mode accepts grouped count by a field in `count_by`.
Ordering is fixed. Request 1 to 100 rows and pass the returned next_cursor as
the cursor argument of execute_srql with the same query to continue forward.

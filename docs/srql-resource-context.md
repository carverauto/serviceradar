# Resource context on SRQL rows

Use this runbook to check a rollout against the
[SRQL resource context contract](docs/srql-language-reference.md#resource-context).
The reference covers query shapes, guest matching, availability, evidence
windows and coverage.

## Check when the identity was observed

For a resolved row, `resource_context.identity_observations` breaks down
the UTC timestamps used to bind the subject. A direct device has only
`subject_last_seen_at`, the last contact with that device. For a guest this
is the guest device's last contact. The guest also has three other fields.

- `collection_target_last_seen_at` records contact with the collection target.
- `host_inventory_at` is the oldest host inventory observation used for
  placement, including the original host lookup and verified cluster members.
- `guest_inventory_at` records the guest inventory observation even when
  runtime is unknown.

The earliest value equals `identity_observed_at`. Use that summary to
check the age of the whole binding. Contact and inventory times do not
establish availability. A state change can predate the last contact.

Unresolved, ambiguous and incomplete rows omit the breakdown. Older
servers also omit it after rollback. Treat missing component times as
unknown. Do not substitute the summary or an availability timestamp.

## Check compatibility as the caller

1. Read `GET /api/srql/catalog` or call MCP `get_srql_catalog` with
   `entity=events`. Inspect `entities.events.resource_context` for version 1,
   token `context:resource`, field `resource_context`, output `json`, shape
   `rows` and `max_limit` 20. Check logs and alerts independently. Use the
   caller's scoped catalog even if another caller has already checked it.
2. With source and device read access, use the builder, `POST /api/query`
   or MCP `execute_srql` with the same query string. Start with one row.

   ```text
   in:events time:last_1h sort:time:desc limit:1 context:resource
   in:logs time:last_1h sort:timestamp:desc limit:1 context:resource
   in:alerts time:last_1h sort:triggered_at:desc limit:1 context:resource
   ```

3. Check each returned row for `resource_context.version == 1`. An empty
   page cannot verify the response shape. On continuation keep the query
   and pass the source cursor separately. The server rechecks access and
   observes current inventory again. Use the modifier only once.
4. Compare the detail view and MCP result for the same synthetic event.
   For a peer-host match, check that the guest, collection target and
   current host link to their respective device UIDs. For a duplicate VM
   number across hosts, expect `ambiguous` with `multiple_matches`, no
   subject and no subject evidence. Confirm the original event is unchanged
   in both cases.
5. Check each evidence family's coverage before interpreting an empty list.
   A matching UID alone cannot establish cause or recovery. Keep projected
   fields out of raw exports and rule inputs.

## Rollback

Remove the modifier from saved queries and automated clients first. For
built-in detail views, roll back the consumer to a source-only version
before retiring resolver support. A missing capability keeps detail reads
source-only. An explicit unsupported read model allows one plain retry.
Preserve authorization failures and other errors. Recheck a known source
ID and confirm ordinary pagination and exports still work. The projection
requires no backfill or source data rollback.

## Verify before rollout

Run `bazel test --config=remote //elixir/web-ng:unit_tests`. The synthetic
`GuestContextTest` sends the same one-row event query through the detail
reader and MCP runner. It checks the rendered links, source SQL and
parameters, and the collision result.

The plain request uses one source read. The peer-host example with event
and device permissions adds eight scoped SRQL reads per page, including
availability history and anomaly episodes. The twenty-row repeated-reference test
exercises batching without a source timestamp, so it skips history.

A temporary experiment timed 31 paired synthetic runs of the same
one-row query through in-process `execute_srql`. The median was
0.827 ms for the plain query and 3.634 ms with `context:resource`.
The readers were synthetic, and the detail component was rendered
separately and not timed. No transport, database or network was
involved. These figures only compare application-layer overhead.
They are not a database benchmark or a latency target. No browser
session and no deployed database have been used for verification
yet, so the deployment check below still applies.

For a deployment check, alternate plain and projected requests over the
same fixed interval, caller, page size and backend. Record elapsed time
and reader counts separately from any side streams. Compare source IDs,
ordering and cursors. Inspect the `[:serviceradar, :srql, :resource_context]`
telemetry event for projection duration in native time units, row count
and outcomes. Measure end-to-end time separately. Synthetic readers omit
network and database costs. Reject a rollout that modifies source records,
repeats guest resolution in the client or substitutes the collector after
a collision. Existing MCP audit events still apply.

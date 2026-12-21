# Resource context on SRQL rows

Use this projection when the device collecting a signal may differ from the
affected resource. For example, a host can report pressure on a VM currently
running on a peer. Use the guest UID for reachability. Keep the reporting
host and the current host separate. Neither proves where the VM ran when
the event occurred.

## Check compatibility as the caller

1. Read `GET /api/srql/catalog` or call MCP `get_srql_catalog` with
   `entity=events`. Inspect `entities.events.resource_context` for version 1,
   token `context:resource`, field `resource_context`, output `json`, shape
   `rows` and `max_limit` 20. Check logs and alerts independently. Use the
   caller's scoped catalog even if another caller has already checked it.
2. With source and device read access, use the builder, `POST /api/query`
   or MCP `execute_srql` with the same query string. Start with one row.

   ```text
   in:events time:last_1h limit:1 context:resource
   in:logs time:last_1h limit:1 context:resource
   in:alerts time:last_1h limit:1 context:resource
   ```

3. Check each returned row for `resource_context.version == 1`. An empty
   page cannot verify the response shape. On continuation keep the query
   and pass the source cursor separately. The server rechecks access and
   observes current inventory again. Use ordinary row queries only. Arrow,
   aggregates, buckets and repeated modifiers are unsupported.

## Interpret the answer

- Compare `source_at` with `checked_at`. The oldest identity observation is
  `identity_observed_at`. For a resolved `cluster_guest`, the affected
  `subject.uid`, `collection_target.uid` and `resident_host.uid` can all
  differ. Runtime and probe availability are independent observations.
  A running guest can be unreachable. Missing availability is unknown.
- For `unresolved`, `ambiguous`, `stale` or `incomplete`, preserve the source
  and surface the reason. Never substitute the collector or look up a VM
  by number alone. Use the returned identities for links. Keep projection
  fields separate from raw source exports and rule inputs.
- `source_links.alerts` identifies alerts originating from this event, even
  if the alert has no device. Separately, `evidence.transitions`,
  `evidence.alerts` and `evidence.anomaly_episodes` describe the same current
  subject after the source through the check, within the last hour. A
  matching UID alone cannot establish cause or recovery.
- Read each family's coverage and time bounds before interpreting items.
  Only a complete empty window supports saying no match was found in that
  window. Partial or unavailable results leave gaps. Omitted families can
  reflect access restrictions. Never infer the absence of older open alerts.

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
parameters, and rejects a second guest with the same number in the cluster.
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

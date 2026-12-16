## Context

Rust already validates fleet filters and returns a structured read model.
Both backend dispatch paths in Web-NG SRQL currently send read models to
FleetQuery. Adding another producer of that shape without separating the
routes could run the wrong executor or lose the caller's scope.

Rust also owns SRQL cursors today. It resolves relative and default time
windows against the current clock on every call, and decodes or mints
offset and keyset cursors in plan and translate. Existing pagination
callers resend the unchanged query text with the cursor. Rust has no
caller scope and no provider snapshot, so it cannot bind a provider cursor
to either.

## Decisions

### 1. Closed plans and one parser

Reserve two canonical plural entity names. Compile a distinct versioned
provider plan in rust/srql. Include the entity, read mode, typed
predicates, the canonical time specification as written (relative token,
absolute bounds or the entity default), the interval resolved for this
call, ordering, page size and optional aggregate. Reject unsupported
operators and combinations during translation. Keep SQL and fleet plans
unchanged. Reject ambiguous or unknown plans before execution. Native
callers without a scoped adapter return an unsupported execution error.

Use a closed host field catalog. Treat IDs as opaque bounded ASCII strings
so numeric IDs retain precision across JSON and Arrow.

| Entity | Fields |
| --- | --- |
| Both, mandatory | id, case_id, revision, updated_at |
| Both, optional | status, priority, coverage, sources, device_uid |
| Cases | title, summary |
| Recommendations | action, disposition, confidence, basis, follow_up, verdict, reasons, shadow, model_version |

A provider declares each entity it enables and the optional fields it
supplies from this list. Every enabled entity must declare the four
mandatory fields, because identity, latest-revision selection, the history
key, time windows and cursor ordering depend on them. The host rejects a
capability declaration that omits one, names an unknown field or enables
an unknown entity, and then treats the provider as unavailable.

Use positive integer revisions, UTC timestamps, boolean shadow and optional
numeric confidence in [0,1]. `sources` is a bounded list of at most 32
entries of `{source_kind, source_id, source_revision}`. It is the record's
evidence. `reasons` is a bounded list of at most 16 text values explaining
the policy verdict. `model_version` is bounded text. All other fields are
bounded text. Missing values stay null. Reject filters on unsupported
fields. The filter keys are exact `id:`, `case_id:`, `revision:`,
`status:`, `priority:`, `device_uid:`, `action:`, `source_kind:` and
`source_id:`, comparisons on `confidence:`, and `time:` windows on
updated_at. `source_kind:` and `source_id:` are virtual keys that match
entries in `sources` and are available only when the provider declares
`sources`. Reject `source_revision:`, any filter on `sources:` itself,
free text, arbitrary expressions, joins and writes. A source kind and ID
supplied together must match the same entry in `sources`. Keep a
single row per record revision even with many sources. Never infer an
event class or confidence from a recommendation.

### 2. Latest and history read modes

The default mode is latest. For each record id, latest is the highest
revision in the provider snapshot. A record is returned only if that
revision passes authorization. The host never substitutes an older
revision when the latest one is withheld. `revision:` is rejected in
latest mode.

`history:true` is a control token, not a field. Only `in:cases` and
`in:recommendations` accept it, and other entities keep their current
handling of a `history` key. History mode requires exactly one exact
`case_id:` value on both entities. It returns every retained revision of
that case, or of the recommendations attached to it, whose updated_at lies
in the window. An optional exact `revision:` keeps only rows with that
revision number inside the active window. It identifies at most one row
on `in:cases`, and on `in:recommendations` when paired with an exact
`id:`. History rejects aggregates, `id:` lists, multiple case IDs and
any other value for the token.

```
in:cases case_id:"case-0001"
in:recommendations status:open time:last_7d limit:20
in:cases history:true case_id:"case-0001" time:last_30d
in:recommendations history:true case_id:"case-0001" id:"rec-0001" revision:3 time:last_30d
in:recommendations action:review stats:"count() as total by action"
```

Both modes use a default of 20 and maximum of 100 rows. Lists and history
default to a 24-hour window and allow at most 30 days. An exact id or
case_id lookup in latest mode may omit time and then has no window. Sort by
updated_at descending, then id and revision descending. Support bounded
counts by status and by recommendation action, in latest mode only,
using the standard `stats:"count() as <alias> by <field>"` syntax.

Outcomes stay distinct and are identical in JSON, Arrow and MCP:

- Absent: an unknown, invisible or retention-expired case or revision
  returns a successful empty result. The three are indistinguishable.
- Unsupported: a disabled entity, an undeclared field or a provider that
  does not declare history support returns an unsupported error before the
  adapter is called.
- Expired cursor: a cursor past its expiry returns a cursor-expired error.
  The client restarts from the first page.
- Revoked: a missing scope or a lost entity grant returns forbidden, even
  with a cursor that was valid on the previous page.

### 3. Cursors and frozen time

Provider cursors belong to the Web-NG scoped executor, not to rust/srql.
For provider plans Rust neither decodes an incoming cursor with its
offset or keyset decoder nor mints offset cursors. It passes the request
cursor through unchanged and returns no next or previous cursor.

On the first page the executor resolves the interval once and asks the
adapter for a snapshot. It signs a forward-only cursor that carries the
snapshot reference, the last row's ordering key (updated_at, id, revision),
the resolved UTC interval, the principal and scope, an expiry, and a digest
of entity, read mode, canonical filters, canonical time specification,
and ordering. Page size is not bound, so a caller may request a different
page size on each continuation. On a continuation page the executor recomputes
the digest from the newly translated plan and compares it with the
cursor. It compares the canonical time specification, never the interval
Rust just re-resolved. It then executes with the frozen interval from the
cursor. A changed query, scope, entity or read mode, a tampered or
foreign cursor, or a snapshot the provider no longer holds is rejected as
an incompatible cursor. A request with `direction: "prev"` on a provider
plan is rejected before the adapter is called. Authorization is rechecked
on every page.

### 4. Trusted execution boundary

Configure a fixed adapter in deployment configuration. It accepts a typed
plan and current authenticated scope. It exposes capabilities and read
operations only. It must authenticate any remote peer and bind requests to
the current deployment and principal. Do not forward user credentials,
raw SRQL, client-controlled endpoints or SQL. A remote transport requires
bounded timeouts, response bytes and row counts. Do not retry automatically.
Validate the response against the negotiated version, field list, scalar
types, list bounds and other bounds before shaping JSON or Arrow. Reject
extra fields, raw source payloads and arbitrary nested results. Keep
unavailable, unsupported, disabled, forbidden and valid empty results
distinct. Never fall back to SQL.

Add explicit read permissions for cases and recommendations in the RBAC
catalog. Preserve existing API and MCP grants. Require current_scope even
for internal callers that otherwise permit nil scope. Check entity rights
before disclosing provider availability. Check provider entitlement at
discovery and every execution. Require the provider to enforce access to
every contributing source of each revision using current host
authorization before filtering, paging or aggregating. If it cannot
establish this, withhold that revision. In history mode each revision is
judged on its own sources. Revision numbers are provider-assigned, and
gaps left by withheld revisions carry no meaning. Recheck on every page.
Never include hidden records or revisions in totals, has-more indicators,
source links or case detail. Use the same adapter from both Web-NG
dispatch paths. No alternate endpoint or user-selected module.

### 5. Discovery and clients

Expose only supported, enabled and permitted entities, fields and the
history mode in scoped discovery. Keep the builder and MCP grammar aligned
with the Rust field catalog. Mark optional entities as conditional in
static documentation. MCP reads both entities only through the existing
`execute_srql` tool and scoped discovery, so it inherits the scoped
executor and its outcomes. `execute_srql` gains an optional `cursor`
argument, forwarded to `Access.execute_query/2`, so MCP clients can
redeem the next cursor it returns. Callers that omit it are unaffected.
No case-specific MCP tool is added, and the
static MCP tool list does not change when a provider is enabled. A case
read grants no recommendation access. Render returned prose as untrusted
data. The contract confers no authority to run an action.

## Rollout

Ship disabled. Verify with a synthetic provider first. Activation requires
a compatible adapter and explicit role grants. Removing the adapter disables
discovery and execution immediately without affecting existing queries.

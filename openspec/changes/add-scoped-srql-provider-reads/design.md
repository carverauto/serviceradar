## Context

Rust already validates fleet filters and returns a structured read model.
Both backend dispatch paths in Web-NG SRQL currently send read models to
FleetQuery. Adding another producer of that shape without separating the
routes could run the wrong executor or lose the caller's scope.

## Decisions

### 1. Closed plans and one parser

Reserve two canonical plural entity names. Compile a distinct versioned
provider plan in rust/srql. Include the entity, typed predicates, resolved
UTC interval, ordering, page size and optional aggregate. Reject unsupported
operators and combinations during translation. Keep SQL and fleet plans
unchanged. Reject ambiguous or unknown plans before execution. Native
callers without a scoped adapter return an unsupported execution error.

Use a closed host field catalog. Treat IDs as opaque bounded ASCII strings
so numeric IDs retain precision across JSON and Arrow. Start with these
fields where supplied by the provider.

| Entity | Scalar fields |
| --- | --- |
| Both | id, case_id, revision, updated_at, status, priority, source_kind, source_id, device_uid |
| Cases | title, summary, coverage |
| Recommendations | action, disposition, confidence, rationale, follow_up, verdict, shadow |

Use positive integer revisions, UTC timestamps, boolean shadow and optional
numeric confidence in [0,1]. Other fields are bounded text. Missing values
stay null. A provider must declare supported entities and fields from the
host list. Reject filters on unsupported fields. Allow exact identity,
source, device, status, priority and action filters, confidence comparisons,
and time windows on updated_at. Reject free text, arbitrary expressions,
joins and writes. A source kind and ID supplied together must match the
same contributing source. Keep a single row per record even with many
sources. Never infer an event class or confidence from a recommendation.

Return latest revisions by default. Require one exact case ID for bounded
history. Use a default of 20 and maximum of 100 rows, a default 24-hour
window for lists and a maximum 30-day interval. Exact current ID lookups
may omit time. Sort by updated_at descending, then id and revision descending.
Bind signed, expiring cursors to a stable provider snapshot, scope, entity,
filters, resolved time and ordering. Reject incompatible or stale cursors.
Support bounded counts by status and by recommendation action only.

### 2. Trusted execution boundary

Configure a fixed adapter in deployment configuration. It accepts a typed
plan and current authenticated scope. It exposes capabilities and read
operations only. It must authenticate any remote peer and bind requests to
the current deployment and principal. Do not forward user credentials,
raw SRQL, client-controlled endpoints or SQL. A remote transport requires
bounded timeouts, response bytes and row counts. Do not retry automatically.
Validate the response against the negotiated version, field list, scalar
types and bounds before shaping JSON or Arrow. Reject extra fields, raw
source payloads and arbitrary nested results. Keep unavailable, unsupported,
disabled, forbidden and valid empty results distinct. Never fall back to SQL.

Add explicit read permissions for cases and recommendations in the RBAC
catalog. Preserve existing API and MCP grants. Require current_scope even
for internal callers that otherwise permit nil scope. Check entity rights
before disclosing provider availability. Check provider entitlement at
discovery and every execution. Require the provider to enforce access to
every contributing source using current host authorization before filtering,
paging or aggregating. If it cannot establish this, withhold the whole
record. Recheck on every page. Never include hidden records in totals,
has-more indicators, source links or case detail. Reject a revoked scope.
Use the same adapter from both Web-NG dispatch paths. No alternate endpoint
or user-selected module.

### 3. Discovery and clients

Expose only supported, enabled and permitted capabilities in scoped
discovery. Keep the builder and MCP grammar aligned with the Rust field
catalog. Mark optional entities as conditional in static documentation.
Route execute_srql and the typed case lookup through the same scoped
execution boundary. Bind the case ID with Mcp.SrqlBind, extending the
bounded identifier type only if required. A missing or invisible case has
the same empty result. A case read grants no recommendation access.
Render returned prose as untrusted data. The contract confers no authority
to run an action.

## Rollout

Ship disabled. Verify with a synthetic provider first. Activation requires
a compatible adapter and explicit role grants. Removing the adapter disables
discovery and execution immediately without affecting existing queries.

# Design

## One projection on an existing page

```text
in:events time:last_1h context:resource limit:10
in:logs time:last_15m context:resource limit:10
in:alerts time:last_1h context:resource limit:10
```

The Rust parser recognizes one top-level modifier, validates the query shape
and returns a typed projection flag with the translated plan. Quoted text,
aliases and filters follow normal parsing. No caller parses query strings
with a second grammar. Preserve the flag on replanning. Reject repeated,
unknown or incompatible modifiers before fetching rows. A translator cannot
silently drop the projection. Execution paths without an authorized resolver
reject it, including Arrow in v1.

The scoped JSON executor in Web-NG owns one batch operation after ordinary
source pagination. Use the original source cursor and enrich only returned
rows. Existing entity and field restrictions apply before any lookup. An
explicit projection needs the source permission and devices.view. Detail
pages without both keep their existing authorized source view. Check scope
on every request including continuation. Never synthesize a privileged scope.

Use the configured source reader for each entity. Keep current inventory in
CNPG. Read telemetry through the selected StarRocks or CNPG path, with no
parallel reads or fallback. A cross-store SQL join would couple pagination
to inventory churn. A separate entity would make callers reconstruct source
ordering and correlate a second page. Neither is necessary.

## Result contract

Each row receives a reserved server-owned `resource_context` object. Original
source fields, including nested user-supplied fields of the same name, cannot
supply this object. The example is synthetic and abbreviated.

```json
{
  "version": 1,
  "resolution": "resolved",
  "basis": "cluster_guest",
  "source_at": "2025-02-10T04:00:00Z",
  "checked_at": "2025-02-10T04:02:00Z",
  "collection_target": {"uid": "sr:d42c0ddf-4038-4302-b659-e354963aa184"},
  "subject": {
    "kind": "vm",
    "uid": "sr:df26799a-f119-4f07-a422-6651eff12880",
    "runtime": "running",
    "runtime_observed_at": "2025-02-10T04:01:30Z",
    "available": true,
    "observed_at": "2025-02-10T04:01:38Z"
  },
  "resident_host": {"uid": "sr:6003ce95-491f-449f-afc6-53a1ccb0bd0f"},
  "identity_observed_at": "2025-02-10T04:01:20Z",
  "evidence": {
    "transitions": {
      "coverage": "complete",
      "from_exclusive": "2025-02-10T04:00:00Z",
      "through": "2025-02-10T04:02:00Z",
      "items": []
    }
  }
}
```

Use UTC timestamps. `source_at` is the source occurrence or alert trigger
time, nullable if unavailable. `checked_at` anchors the inventory and evidence
window for this page. `identity_observed_at` is the oldest observation used
to validate the binding. Keep runtime, device availability and probe changes
separate, with their own observed times when present. Unknown values are null
or omitted, never coerced to false. Labels come only from authorized inventory.
A current binding makes no claim about residency at source time. Reading an
older page can return different current context. Consumers preserving an
assessment must retain its original facts and check time separately.

## Resolve once

Implement one platform resolver invoked by the scoped executor. Reuse the
semantics of EventDeviceReference, the structured log device metadata and
alert device references. Normalize trusted producer fields into typed
collection target and subject references. Distinguish a direct device
(`basis: direct_device`) from a target with a narrower subject. Exclude
untyped source/destination pairs and labels from automatic selection.
For alerts with only a linked event, follow its exact event ID once under
event access. Both readers search the same explicit UTC interval: the 24
hours ending at the page check time truncated to the whole second. An older or
unreadable event leaves the subject unresolved. An alert device UID alone
describes the alert device.
Do not infer a guest from a linked event the caller cannot read.

Provider adapters supply typed references and validate relationships using
the same bounded inventory batch. Keep provider syntax out of the UI, MCP
and client code. Prefer structured identity. For legacy Proxmox pressure
events the plugin's target prefix identifies the collection device. A
validated producer, unambiguous target, guest type and VM number are needed
to use a condition key. Conflicting structured and embedded references stop
resolution. Missing or malformed guest identity cannot fall back to direct
host health.

1. Resolve each canonical target against active inventory. Require a single
   authoritative virtualization host for a guest reference.
2. For a cluster UUID obtain the complete host membership including the
   original target. Require consistent controller, integration and cluster
   identities. Without a cluster identity restrict to the exact host.
   Malformed identity is a gap. Discard ambiguous anchors before batching.
3. Require exactly one matching guest number in scope, then validate type,
   ownership, authoritative identity and the active guest device. Reject
   shared guest identities, aliases of hosts and conflicting placements.
   An explicitly offline member without an assigned device can remain in
   membership only when complete guest inventory shows it hosts no guests.
   It cannot supply the subject or any probe.
4. Use a five-minute freshness bound for virtualization membership and guest
   observations. Recheck the oldest contributing timestamp before returning.
   Preserve a separately verified collector on failure. Use canonical IDs
   rather than names, network addresses or a VM number in isolation.

Return `resolution` of `resolved`, `unresolved`, `ambiguous`, `stale` or
`incomplete`. Only resolved rows have a subject and subject evidence;
originating source links do not depend on resolution.
Missing identifiers or unsupported producers are unresolved. Multiple or
conflicting candidates are ambiguous. Expired observations are stale.
Incomplete pages, timeouts or unavailable required inventory are incomplete.
Check completeness before claiming uniqueness. Do not expose hidden candidates.

## Related observations and limits

Subject evidence for a resolved subject uses only its exact UID. Read active
probe transitions, alerts and anomaly episodes independently under their
existing permissions. Omit an unauthorized family entirely, including counts,
links and error hints. For authorized families use the interval after the
source through the page check time, capped to the most recent hour. Mark
clipped windows partial. Missing or future source time yields unavailable
evidence. Compare occurrence times at native precision. Return source
references and times, transition states and conflicts. Do not report an older
open alert as absent on the basis of this window. A transition describes
reachability only.

Source links are separate from subject evidence. For an event row, alerts
whose event ID exactly matches the row's event ID are originating links,
eligible whether the alert's device UID is null, differs from the subject or
the subject is unresolved. They require event and alert access, may share the
source timestamp, and count against the same page read, time and byte budgets.
Return them under `source_links.alerts` with their own coverage. A link does
not associate the alert with any device or imply impact, and it never adds
to subject evidence. Fetch them once per page using the alert reader's
bounded `event_id` list filter.

Start with at most 20 source rows per page (clamp the effective limit before
planning and expose normal continuation), 16 additional batched reader calls
including cursor reads, 200 candidate rows per family across the page,
and three newest references per family per source. Bound supplemental reads
to two seconds within the original deadline and 64 KiB serialized context
per page. Reserve space for per-row coverage first. Deduplicate repeated
targets. Use set-based typed parameters, stable time and ID ordering and
one query plan per family with bounded continuation. Never re-enter the
projection for internal reads. No per-row network calls or cross-request cache.

Mark evidence coverage complete only after exhausting the requested interval.
Truncation, ambiguous same-time transitions or conflicting probe records are
partial. Failed checks are unavailable. Never infer a state from a truncated
or contradictory transition set. On inventory truncation withhold dependent
bindings. Preserve independent completed checks. Base query failures retain
the original error. Record timings, counts and coverage reasons without
identifiers, payloads or raw queries.

## Adoption and rollback

Deliver parser and execution together behind capability discovery. Exercise
both telemetry backends before enabling the builder and detail pages.
Consumers compare old and projected answers using synthetic fixtures,
switch to the projection once advertised, then remove local matching logic.
Older deployments keep their source-only views. Roll back by disabling
projection requests before removing support. No source history is rewritten.
This is independent of trace correlation and device merge decisions.

## Consumer verification

Use the existing scoped catalog to advertise `context:resource` per source,
including its effective limit and supported output. The builder preserves it
when filters change and removes it on incompatible entity changes. The
existing execute_srql path passes it through with the caller's scope. Do not
include context in raw OCSF exports or use it to rewrite an event's device.

For each subject evidence family return `coverage`, `from_exclusive`, `through`
and `items`. Use keys `transitions`, `alerts` and `anomaly_episodes` under
`evidence`. Read `coverage` and `items` for originating alerts separately from
`source_links.alerts`. The exclusive lower bound on subject evidence does
not apply to these links. A reference carries its normal
entity key, time and relationship (`same_device` for evidence,
`originating_event` for source links). Include only a validated
entity-specific pivot. Retain both states and the conflict flag for
transitions. Label all evidence as current-identity correlation, with no
derived cause, outage or recovery. Check destination permissions again on
navigation.

Synthetic acceptance checks compare a peer-host result and a same-number
collision through detail views and execute_srql. Verify source-only views
under restricted access, then withdraw capability discovery and exercise
rollback. No consumer may silently substitute the collection device.

## Version 1 wire details

The internal translator returns a read model with kind `resource_context`,
version 1, canonical entity and a nested `source` containing SQL and typed
binds. Only server translation can supply this plan. Top-level SQL and binds
are empty. Pagination is the source pagination. Reject unknown versions.
The public row instead contains the following context fields.

Use RFC 3339 UTC with a Z suffix and up to nine fractional digits. Preserve
native precision in comparisons and serialization. Always include version,
resolution, source_at and checked_at. For successful bindings include basis
(`direct_device`, `host_guest` or `cluster_guest`), identity_observed_at and
subject with kind and uid. The peer example above illustrates cluster_guest.
A host_guest binding uses a standalone host. Optional runtime and available
values use runtime_observed_at and observed_at respectively. Omit an unknown
value and its timestamp together.

For failed bindings include one reason from the table. Never include raw
reader errors or candidate identities. Determine completeness before
uniqueness, then validate freshness before returning a binding.

| Resolution | Stable reason values |
| --- | --- |
| unresolved | missing_reference, unsupported_reference, invalid_reference, no_match |
| ambiguous | conflicting_references, multiple_matches, shared_identity |
| stale | expired_identity |
| incomplete | truncated_inventory, inventory_unavailable, deadline, byte_limit |

For each authorized evidence family, items have entity, id, time and
relationship. Transition items additionally carry previous_state, state
and conflict. Use coverage complete with no reasons, partial with reasons
from window_clipped, item_limit, candidate_limit, conflict or byte_limit,
or unavailable with missing_time, future_time, reader_error, deadline or
read_limit. Use a `reasons` array. Omit unavailable bounds when no window
exists. Originating links use the same item and coverage conventions without
a subject window. Never derive negative evidence from omitted families.

These synthetic examples omit optional evidence families.

```json
[
  {
    "version": 1, "resolution": "resolved", "basis": "direct_device",
    "source_at": "2025-02-10T04:00:00.123456Z", "checked_at": "2025-02-10T04:01:00Z",
    "identity_observed_at": "2025-02-10T04:00:57Z",
    "subject": {"kind": "device", "uid": "sr:dae13b8c-7a8a-4e23-a63b-b8129ce67015"}
  },
  {
    "version": 1, "resolution": "ambiguous", "reason": "multiple_matches",
    "source_at": "2025-02-10T04:00:03Z", "checked_at": "2025-02-10T04:01:00Z",
    "source_links": {"alerts": {"coverage": "complete", "items": [
      {"entity": "alerts", "id": "0130ef9a-6125-4681-b77d-1424531197db",
       "time": "2025-02-10T04:00:03Z", "relationship": "originating_event"}
    ]}}
  },
  {
    "version": 1, "resolution": "unresolved", "reason": "unsupported_reference",
    "source_at": null, "checked_at": "2025-02-10T04:01:00Z"
  }
]
```

# Expose observation times behind SRQL resource identity

## Why

A collector can see a VM on a different host. The oldest timestamp behind
that match tells an operator how old the binding might be. It cannot tell
them whether a delayed membership refresh, a stale guest record or an old
device observation accounts for that age. A consumer that needs those
times would have to repeat the inventory lookup and might observe a
different placement.

## What Changes

Extend the existing scoped JSON `context:resource` v1 response with an
optional `identity_observations` object. Return timestamps already used
to resolve the subject. Keep `identity_observed_at` as the oldest input.
Use UTC and the existing timestamp encoder.

| Field | Direct device | Verified guest |
| --- | --- | --- |
| `subject_last_seen_at` | Device last seen | Guest device last seen |
| `collection_target_last_seen_at` | Omitted | Collector device last seen |
| `host_inventory_at` | Omitted | Oldest observation from initial host and all members used to verify placement |
| `guest_inventory_at` | Omitted | Guest inventory observation, even when runtime is unknown |

A standalone host contributes its own observation. A clustered host may
appear in the initial read and again in the member list. Use the earlier
time for that host, even after a refresh. The host minimum describes the
verified group, not just the resident.

For example, a synthetic group observed at 10:01 UTC and a guest observed
at 10:04 UTC can coexist with device observations at 10:03 and 10:05 UTC.
The oldest input remains 10:01 UTC. A later probe transition or a later
check does not change when membership was observed.

## Impact

- Extends the active `add-srql-resource-context` contract in Web-NG.
  Consumers may continue to use the summary. A missing breakdown means
  unknown detail. Never fill the component fields with the summary.
- Keep the existing access checks, source fields, pagination, byte limit,
  deadlines and number of reads. No new query syntax, storage, permissions,
  identity algorithm or historical placement claims.
- Verify scoped API and MCP parity. Roll back by omitting the new object.
  A consumer that needs component times must tolerate its absence.

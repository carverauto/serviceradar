# Design

## Follow one reading

1. On startup the coordinator seeds missing entries from the built-in
   catalog using fixed IDs. Existing operator and plugin rows keep their
   provenance. Add optional display metadata to the catalog contract.
   Supply built-in presentation defaults by stable template ID and base
   OID so an upgrade does not have to overwrite saved templates.
2. Device Details reads the resolved device, effective polling owner,
   selected template IDs, credential availability and recent observations.
   The profile editor at `/settings/snmp` remains the place for fleet changes.
   Loading the page causes no SNMP requests.
3. Show groups suggested by device evidence such as sysObjectID or observed
   OIDs. Let an operator search the entire authorized catalog by name, vendor,
   numeric OID or MIB symbol. A MIB defines a possible reading. Only an
   observation proves that a specific device exposed it.
4. An explicit support check uses the authorized agent, target, profile
   credentials and existing diagnostic transport. Bound the number of
   OIDs, rows, bytes and elapsed time. Fetch scalar instances and sample
   selected columns. Do not walk an enterprise tree. Display incomplete
   evidence and never schedule a poll from this action.
5. Preview the exact effective selection and poll cost before applying it.
   A saved change invalidates the affected agent config. The embedded
   poller receives ordinary GET and bounded WALK definitions, including
   type, scale, interval and row limits. Report pending delivery until
   the agent applies the config. Distinguish that from a successful poll.
6. The agent emits through the existing SNMP metric path. The writer updates
   current device facts, including text, and routes numeric history to
   the active telemetry store. The device page reads the resulting rows.

## Ownership and selection

Resolve the device's canonical UID and management address before preview.
Use the existing SNMP profile compiler for query targets, explicit targets,
priority and agent ownership. Show the winner and any shadowed selection.
Require profile management permission to mutate, diagnostic permission to
sample and device read scope to view results. Never return credential bytes.

Persist a device selection as a scoped overlay owned by the effective profile
and canonical device. Store template references and selected base OIDs,
not copied credentials or compiled configs. Apply the overlay inside target
compilation after source selection and before the final OID conflict check.
Apply it to both explicit and query-derived targets. Extend shared OID set
deduplication to key on the effective set. Do not change polling for other
members of a shared profile. A profile ownership change invalidates the
overlay until reviewed. When there is no eligible profile, offer the
existing profile setup flow with the device preselected.

Preview and apply use the same resolver. Reject stale previews if ownership,
templates, authorization, device identity or effective settings changed.
Merge identical definitions once, report conflicting type or scaling with
the source of each, and leave the working config intact on failure. Disabling
an overlay removes only what it introduced. Explain readings retained by a
fleet profile. Templates share the profile interval. Do not promise per-OID
schedules. Use existing config invalidation and audit paths.

## Reading model

- A scalar uses its full instance OID and an empty index. A walk retains
  the configured column and the full relative index as a string. Use the
  configured prefix to reconstruct the instance OID exactly once.
- Group by device, table identity and full index. A drive and a pool can
  both have row 3. A nested sensor can have row 3.7. Neither is an ifIndex.
  Only known interface columns populate interface identity.
- Template presentation hints may specify group, label column, unit, scale,
  semantic type, enum labels and display precision. Resolve MIB defaults
  where appropriate. Allow plain numeric OIDs with no MIB. Use the exact
  index when a label is missing or repeated. Text stays text even if numeric
  in appearance. Preserve raw values and unknown enum codes.
- Current facts use the existing device, instance OID and index identity.
  Join label observations within the same device, table and collection
  window. Never turn a stale label into current identity. A hardware change
  at an index starts a visible discontinuity when identity evidence changes.
  Do not claim durable part identity from row number alone.
- Chart gauges as levels and counters using existing reset-aware semantics.
  A decreasing free-space gauge stays a level even on a Counter64 wire.
  Decode states using the specific object's enum. Apply scale once.
  Keep storage units explicit. Derive bytes only from matching size and
  allocation-unit observations for the same row and sample window.

## API and presentation

Add authenticated device-scoped operations under
`/api/devices/:uid/snmp` for readings, candidates, support checks,
selection preview, apply and disable. Follow existing API conventions for
methods, pagination, async job status and error responses. Enforce the same
scope, permissions, validation and audit in domain services for web, CLI
and API clients. Return only authorized observations. Carry an opaque
preview revision on writes. Replayed writes are idempotent. Record actor,
device and selection changes without secret material.

Expose current facts through `in:snmp_facts` and indexed series through
`in:snmp_metrics`. Include canonical device, instance and base OID, full
index, name, value and type, units, source profile and observation time.
Return unknown metadata explicitly. Preserve existing interface queries.
Use the current fact resource for latest values and route history through
SRQL to CNPG or StarRocks as configured. Never query both for one series.

The SNMP tab opens with a status summary and grouped readings, independently
of sysmon or interface presence. Present scalar cards and paginated tables.
For a NAS these can be Drives, Pools and Fans. A UPS can instead show
Battery and Output. Keep an Other group for unknown vendor OIDs. Expand a
numeric cell for history scoped to its exact series. Show the original code
beside enum labels and the age beside the last reading. Explain stale,
unsupported, empty, permission-denied, timeout and truncated results.
A missing value must not render as zero. Retain prior data through a failed
poll. Surface the remediation action allowed to the viewer.

## Delivery and rollback

Ship read-only results for existing polls first, then support checks and
preview, then writes. Existing profiles and agent config formats keep their
meaning. Roll back writes by disabling overlays and recompiling affected
targets before removing support for the new settings. Keep history readable.
No new alert engine, automatic vendor polling, arbitrary MIB downloads or
automatic addition of every table row to a dashboard.

# Add resource context to SRQL observations

## Why

An event can name the device that collected the observation while describing
a different resource. For example, a virtualization node polls a cluster and
reports memory pressure for a VM on a peer. Linking the event to the collector
alone sends the operator to the wrong machine. A search by VM number or time
alone can return a convincing match from an unrelated cluster.

Every consumer needs the same answer to two questions. Which resource can we
identify, and what related observations can we safely attribute to it?

## What Changes

- Add an opt-in `context:resource` projection on bounded JSON row queries
  for logs, events and alerts. Keep source IDs, ordering and cursors intact.
- Resolve collection target, subject and current hosting relationships once
  in the platform. Start with structured device references and Proxmox VM
  and container references. Return an explicit gap when identity is uncertain.
- Attach bounded, independently authorized probe history, alert and anomaly
  references with timestamps and coverage. Return alerts whose event ID
  exactly matches an event row as separate source links, even when the alert
  has no device or the subject is unresolved, without implying a device
  association or impact.
- Use this projection in observation details, the query builder and the
  existing MCP query path. Clients can remove local inventory joins once
  they support this contract.

## Impact

Affects the Rust SRQL parser and translation contract, scoped query execution,
inventory reads, Web-NG and MCP discovery. No new service, storage, collector
requirement or data migration. Queries without the modifier keep their current
behavior. The response adds read-time context outside the original OCSF or
OTel payload. It leaves identity reconciliation, alerting, inference and
operational decisions to their existing owners.

## Acceptance

An operator opening a guest breach can distinguish the collection target from
the guest, follow the correct device link, and tell whether the guest changed
reachability after the breach. A client using the same permissions can obtain
the same evidence in one paginated SRQL request. When two plausible guests
exist, neither gets the other's history.

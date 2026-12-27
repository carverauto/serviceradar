# Design

## Context
Three writers clear a tombstone: `Device :restore`, `Device :gateway_restore` and the sync upsert in `inventory/sync/device_writes.ex`. All three, and the mapper, already refuse a tombstone whose `deleted_reason` is retained (`source_retired`, `seed_released`). The operator restore passes `allow_retained: true`.

## Decisions

### D1. Use the retained rule, not a new flag
The operator reasons `ui_delete` and `bulk_delete` join `Device.retained_reasons/0`. One list keeps deciding for every path, including the raw upsert. They are also a named subset, `Device.operator_delete_reasons/0`, because one rule differs: nothing that finds an operator-deleted device may restore it or create a copy of it. The reasons must be written only by operator actions; a test covers every caller that writes them. Existing tombstones with these reasons become permanent on upgrade, with no data migration.

Each path that handles retained tombstones today:
- `BatchResolver`: a sync carrying the deleted device's own source id is withheld on the tombstone and recorded as a sighting. It is not re-seeded onto a new uid, unlike `source_retired`.
- `SourceReactivation`: the return of a retired source id whose last holder an operator deleted is withheld and recorded as a sighting. It neither restores the record nor issues the id to a new one.
- `Resolver` and `BatchResolver`: an `agent_id` identifier that names an operator-deleted device still matches it when no live device matches the check-in, so a check-in reaches that device and is refused, instead of creating another record. A live device is never passed over for the tombstone.
- `MapperResultsIngestor`: its SQL guards use the shared list of reasons, not a copy.
- A source reporting a different source id behind the same MAC gets a record of its own.

Alternative: a `deleted_permanently` column. Rejected: a second rule that every writer would have to learn.

### D2. Purge keeps the decision
The purge already keeps a minimal tombstone (`identity_purged_at`) with its deletion lineage. For an operator deletion the seed walk treats that tombstone like a `source_retired` one: it seeds no device for the address.

This change makes the purge keep more for an operator deletion. Today it clears `name`, `hostname` and `ip` and deletes the `device_identifiers` rows. For an operator deletion it must keep `name`, `hostname`, `ip` and the `device_identifiers` rows, and remove the rest. The daily identifier cleanup (`DeviceIdentifierGcWorker`) must not collect those identifiers by age. Sightings and their acknowledgements must survive the purge. The device's `platform.ocsf_agents` row and every row below it (checkers, service checks, cluster bindings, managed components) must survive too, with `device_uid` still naming the tombstone. Agent link repair already leaves a retained tombstone's agent alone. So the view stays readable, and an address or identifier lookup still reaches the tombstone after the purge.

Tombstones purged before this change have none of this left. They are recognized only by uid and address seed. Every other deletion, its agents included, is purged as before.

### D3. One row per device and observer
`platform.deleted_device_sightings` holds one row per deleted device, observer kind (`sweep`, `mapper`, `sync`, `camera`, `agent`) and observer reference (sweep group, discovery job, integration source, plugin assignment or agent id): address, reported hostname and MAC when present, first seen, last seen and count. Writes are upserts, so a sweep every five minutes does not grow the table. A sighting is dated by the time its source observed the device, or by the database clock when the source carries none: a report from before the deletion records nothing, and an older report arriving late never replaces newer evidence. Address, hostname and MAC each keep the time they were observed, so a report that leaves one out does not stop a later-arriving report from replacing it. Only an address that answered counts for a sweep. The rows are current state, not telemetry, so they live in CNPG. Restoring the device deletes its rows.

A failure to record a sighting is logged and does not fail the ingest.

### D4. A different device at the address
A sweep knows only the address, so it cannot tell the deleted device from a new one. The row shows the reported hostname and MAC next to the deleted device's own. "Add as new device" creates a separate device at that address and leaves the deletion in place; later sweeps then match the live device, because a tombstone is used only when no live device holds the address. Sources that carry a different strong identifier already create their own device.

The new device gets a uid of its own, never the deleted device's uid, even when that uid was derived from the address. It does not use the manual-add path, which restores a tombstone found at the address. "Add as new device" also acknowledges the deleted device's current sightings, exactly as Keep deleted does, so the device leaves the view and the count.

### D5. Keep deleted
"Keep deleted" acknowledges a row, with the operator and time. It leaves the default view and the count, and returns only when a new observer sees the device, or when the reported hostname or MAC changes.

### D6. Device page
A deleted device's own page shows its sightings, acknowledged ones included.

### D7. Agent check-ins
An agent that checks in on an operator-deleted device does not restore it. The agent stays connected and listed as an agent, and keeps its checks, before and after the purge. The sighting is shown first in the view while that agent is online, because a running agent means the host is certainly alive.

## Risks
- A device deleted by mistake no longer returns alone. The view, the count and the existing restore cover this.
- Deleting a host that still runs an agent hides it from inventory while the agent works. `add-device-delete-guardrails` plans to block that deletion.

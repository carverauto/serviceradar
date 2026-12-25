# Design

## Context
Three writers clear a tombstone: `Device :restore`, `Device :gateway_restore` and the sync upsert in `inventory/sync/device_writes.ex`. All three, and the mapper, already refuse a tombstone whose `deleted_reason` is retained (`source_retired`, `seed_released`). The operator restore passes `allow_retained: true`.

## Decisions

### D1. Use the retained rule, not a new flag
The operator reasons `ui_delete` and `bulk_delete` become retained reasons. One list keeps deciding for every path, including the raw upsert. The reasons must be written only by operator actions; a test covers every caller that writes them. Existing tombstones with these reasons become permanent on upgrade, with no data migration.

Alternative: a `deleted_permanently` column. Rejected: a second rule that every writer would have to learn.

### D2. Purge keeps the decision
The purge already keeps a minimal tombstone (`identity_purged_at`) with its deletion lineage. For an operator deletion the seed walk treats that tombstone like a `source_retired` one: it seeds no device for the address. The minimal tombstone keeps the display name and the last address, so the view stays readable.

### D3. One row per device and observer
`platform.deleted_device_sightings` holds one row per deleted device, observer kind (`sweep`, `mapper`, `sync`, `camera`, `agent`) and observer reference (sweep group, job, integration source or agent id): address, reported hostname and MAC when present, first seen, last seen and count. Writes are upserts, so a sweep every five minutes does not grow the table. Only an address that answered counts for a sweep. The rows are current state, not telemetry, so they live in CNPG. Restoring the device deletes its rows.

A failure to record a sighting is logged and does not fail the ingest.

### D4. A different device at the address
A sweep knows only the address, so it cannot tell the deleted device from a new one. The row shows the reported hostname and MAC next to the deleted device's own. "Add as new device" creates a separate device at that address and leaves the deletion in place; later sweeps then match the live device, because a tombstone is used only when no live device holds the address. Sources that carry a different strong identifier already create their own device.

### D5. Keep deleted
"Keep deleted" acknowledges a row, with the operator and time. It leaves the default view and the count, and returns only when a new observer sees the device, or when the reported hostname or MAC changes.

### D6. Agent check-ins
An agent that checks in on an operator-deleted device does not restore it. The agent stays connected and listed as an agent. The sighting is shown first in the view, because a running agent means the host is certainly alive.

## Risks
- A device deleted by mistake no longer returns alone. The view, the count and the existing restore cover this.
- Deleting a host that still runs an agent hides it from inventory while the agent works. `add-device-delete-guardrails` plans to block that deletion.

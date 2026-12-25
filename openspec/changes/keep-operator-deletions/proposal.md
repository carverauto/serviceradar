# Change: Keep operator deletions, and report deleted devices that are seen again

## Why
A device that an operator deletes can come back by itself. A sweep that gets an answer from its old address, a discovery poll, an integration sync or an agent check-in clears the deletion, and only `in:device_revival_audit` shows that it happened. After the retention window the deleted record is purged, and a sweep then adds a new device for the same address.

An operator's deletion is a decision, and evidence must not undo it. The evidence still matters: a sweep that keeps finding something that was deleted is telling the operator that the device is still there, or that another device now uses its address. That must be visible, with a way to bring the device back.

## What Changes
- **Operator deletions are permanent.** A device deleted by a person, singly or in bulk, joins the tombstones that no evidence restores (`Device.retained_reasons/0`). Only an operator restore brings it back. **BREAKING** for anyone relying on a deleted device returning by itself.
- **They survive retention.** The purge still removes the device's data, but keeps its name, hostname, address and identifiers, its sightings, and its agent with that agent's checks. The deletion keeps applying: no source adds a new device for it while the deletion stands.
- **Sightings are recorded.** When a sweep, discovery poll, integration sync, camera inventory or agent check-in reaches an operator-deleted device, the system records who saw it, when, at which address and how often.
- **Operators can see and act on them.** The Devices page gets a "Deleted, still seen" view with a count. Each row offers Restore, Add as new device and Keep deleted. A deleted device's own page shows its sightings, acknowledged ones included. A sweep job shows how many of the hosts it found are deleted devices and links to the same view.
- **SRQL.** `in:deleted_device_sightings` returns the same rows, so they can feed a dashboard or a scheduled report.
- Automatic deletions (expired, merged, source-retired, released seeds) keep their current rules.

## Impact
- Affected specs: device-inventory, sweep-jobs, srql
- Affected code: `Device.retained_reasons/0` and its callers (sweep, mapper, sync, gateway check-in), `Resolver`, `BatchResolver`, `SourceReactivation`, `MapperResultsIngestor`, device cleanup worker, device identifier cleanup worker, one new table and Ash resource, SRQL entity, web-ng Devices page and sweep job page
- Overlaps: `add-device-delete-guardrails` and `stop-name-as-identity-evidence` carry copies of "Restore Soft-Deleted Devices". Whichever is archived later must carry this wording.

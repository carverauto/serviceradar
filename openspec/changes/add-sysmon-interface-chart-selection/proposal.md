# Change: Store Sysmon interface chart choices separately from SNMP collection

## Why
An indexed port reported only by an agent has no SNMP metric catalog, so its page says metrics are enabled but offers no choices. Saving agent chart choices in the SNMP selection would fix the page and damage collection: a port can gain or lose its catalog at any time, and a shared field lets a chart edit remove polling targets, disable threshold rules or erase the other source's selection.

## What Changes
- Offer byte and total packet charts for indexed agent-reported ports without an SNMP catalog.
- Add a nullable `sysmon_metrics_selected` array to interface settings. Unset inherits the stored selection, and an empty array means the charts are hidden.
- Keep SNMP selections, polling targets, thresholds and rules unchanged when agent charts or groups change.
- Reject a Sysmon counter added to the SNMP selection. One already stored there is still read and can be saved unchanged.
- Assign each chart group to one source by its exact counter names.
- Sync the generated event and alert rules of a metric only when its collection or threshold changes, and polling targets only when the SNMP selection is saved.
- Request one SNMP config refresh for a batch of interface saves, including its target and OID writes.
- Reject edits while the stored settings cannot be read, and show metrics as unavailable on the device table.
- Reject a save whose polling target, OID or rule writes fail, so the same save can be retried.
- Reject an SNMP save for a host with more than one target, and a changed selection on a port that lost its catalog.
- Add missing OIDs, move a metric to the OID its catalog names now, and keep the tuning of configured ones.
- Reject a save whose OID is already polled by a counter not named for the interface, and name that counter.
- Treat an OID with and without its leading dot as the same OID, and send agents only the leading-dot spelling.
- Count an explicit target toward a profile's target limit only while it has an OID to poll.
- Refuse definitions of one OID that differ in name or settings, in targets, templates and interface saves, and keep them all stored.
- Derive a packet counter for a polled octet counter only when no configured OID has its name or OID.
- Sync polling from the interface that the save was checked against.
- Keep an existing polling target, with its name, port and credentials, when interface selections change or its last OID is removed, and store no credentials on a generated target.
- Read catalogs stored as JSON strings the same way when choosing the metric source, showing choices and polling.
- Draw a threshold on the 64-bit series of its counter on the details page, device charts and favorites.
- Reject a save when the interface is gone or its metric source changed after the page was shown.

## Impact
- Affected specs: build-web-ui, device-inventory.
- Affected code: interface settings resource and changes, interface details page, device interface table and favorites.
- Migration: one additive, reversible column with no default and no backfill.

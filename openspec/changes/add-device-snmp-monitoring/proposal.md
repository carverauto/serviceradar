# Change: Monitor SNMP readings beyond interfaces

## Why

An operator can graph a network port on a device but cannot follow the same
workflow for a failing disk, a hot power supply, a depleted UPS battery or
a full storage pool. Profiles already accept scalar GETs and column walks.
The missing steps are finding supported readings, selecting them without
losing interface polling, and understanding the resulting rows on the device.

For example, a storage operator should see the drive name, temperature,
health and last observation together. Clicking the temperature should open
the history for that drive. A missing drive reading should prompt a check
of the poll, not a claim that the drive recovered.

## What changes

- Add an **SNMP** tab to Device Details. Present the effective profile,
  polling agent, last result, scalar readings and labeled table rows. Keep
  port charts under Interfaces and event notifications under Traps.
- Offer bounded, authorized checks of supported readings from built-in,
  plugin and custom templates. Record the evidence and its age. Unknown
  support does not prevent configuring a valid custom OID.
- Preview and apply a device-specific selection through the existing SNMP
  configuration path. Include existing interface polls in the preview. Show
  the effective interval, estimated requests, conflicts and missing access.
- Expose the same read, preview, apply, refresh and disable operations to
  authorized clients through a shared service and JSON API. Extend SRQL
  for facts and indexed history. Provide links from readings to history.
- Prove the workflow with a scalar, a multi-row table, a composite index,
  a custom template and an interface on the same synthetic device.

## Scope and dependencies

This covers any SNMP-capable device, including the NAS use case in
[#8111](https://github.com/carverauto/serviceradar/issues/8111). It requires
neither a host add-on nor a vendor plugin. It changes no poll defaults,
adds no parallel poller and needs no database of vendor-specific tables.

The pending [environmental metrics proposal](../add-device-environmental-snmp-metrics/proposal.md)
covers discovery of a curated sensor list. Consume that evidence when present.
This proposal generalizes device selection and display to arbitrary approved
templates. During implementation reconcile the older device settings and UI
tasks with this shared workflow before archiving either proposal. No second
settings resource or dependency on a successful mapper run.

## Impact

Affects snmp-checker, build-web-ui and srql. Reuses profile ownership,
credential resolution, agent config delivery, SNMP collection, JetStream,
the event writer, device facts and the active telemetry backend. The first
milestone is useful for existing observations before any new poll is enabled.

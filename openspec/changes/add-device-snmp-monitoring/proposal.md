# Change: Monitor SNMP readings beyond interfaces

## Why

An operator can graph a network port on a device but cannot follow the same
workflow for a failing disk, a hot power supply, a depleted UPS battery or
a full storage pool. Profiles already accept scalar GETs and column walks.
The missing steps are finding supported readings, loading and materializing
templates into pollable definitions, configuring polling without losing
interface charts or displacing unrelated targets, and understanding the
resulting rows on the device.

For example, a storage operator should see the drive name, temperature,
health and last observation together. Clicking the temperature should open
the history for that drive. A missing drive reading should prompt a check
of the poll, not a claim that the drive recovered.

## What changes

- Add an **SNMP** tab to Device Details. Present the effective profile,
  polling agent, last result, freshness, scalar readings and labeled table
  rows. Keep port charts under Interfaces and event notifications under
  Traps.
- Preserve the missing-only fixed-UUID seeding contract for Standard and any
  other explicitly seeded product templates while exposing seeded, plugin,
  user-defined and unseeded vendor browsing templates in an authorized
  catalog. Require explicit conversion of unseeded browsing entries into
  validated UUID-backed custom templates (with explicit scalar `.0` GET and
  indexed table-column WALK modes) or copied explicit-target OIDs, with no
  implicit seeding or automatic polling. Allow arbitrary approved numeric
  OIDs without requiring discovery evidence or a MIB.
- Establish candidate support and freshness from existing discovery evidence
  and ordinary SNMP polling rather than adding a separate active probe or
  page-load SNMP traffic.
- Preview and apply monitoring changes through existing SNMP profiles and
  explicit targets (`SNMPTarget` and `SNMPOIDConfig`), or a new profile only
  when agent assignment preserves existing coverage. Compute preview by
  comparing actual effective before-and-after compiled configs per eligible
  agent (resolving each agent's single profile from its host device and
  `agent_ids` before target expansion). Report source eligibility (including
  enabled query profiles with no OIDs), displaced profiles or targets,
  query-matched count separately from effectively changed targets and
  unchanged explicit-target overrides, effective interval, estimated poll
  cost, conflicts and missing credentials while preserving existing
  interface polling.
- Expose read, catalog search, vendor template materialization, preview and
  profile or target configuration operations to authorized web, CLI and API
  clients through a shared domain service and authenticated HTTP JSON API.
  Extend SRQL for current facts (`in:snmp_facts`) and indexed history
  (`in:snmp_metrics`), and link numeric readings directly to their history.
- Prove the workflow with a scalar, a multi-row table, a composite index,
  a custom or materialized vendor template and an interface on the same
  synthetic device.

## Scope and dependencies

This covers any SNMP-capable device and references
[#590](https://github.com/carverauto/serviceradar/issues/590) and
[#8111](https://github.com/carverauto/serviceradar/issues/8111) as related
use cases only (this change does not close either issue). It requires
neither a host add-on nor a vendor plugin. It changes no poll defaults,
adds no parallel poller, adds no persistent per-device overlay or separate
active diagnostic probe, and needs no database of vendor-specific tables.

The pending [environmental metrics proposal](../add-device-environmental-snmp-metrics/proposal.md)
covers discovery of a curated sensor list; consume that evidence when
present. The pending [standard templates proposal](../add-standard-snmp-oid-templates/proposal.md)
defines fixed-UUID Standard seeding and **No OIDs** reporting, and the
pending [plugin SNMP requirements proposal](../add-plugin-snmp-requirements/proposal.md)
defines `device_snmp_facts` and plugin template provenance. This proposal
generalizes device selection and display across those shared resources.
During implementation reconcile older environmental device settings and UI
tasks with this shared workflow before archiving either proposal, with no
second settings resource or dependency on a successful mapper run.

This is a design proposal only, not an implementation, live network check,
deployment or approval of future implementation.

## Impact

Affects `snmp-checker`, `build-web-ui` and `srql`. Reuses agent profile
resolution, target ownership, explicit targets, template seeding, scoped
credentials, agent config delivery, SNMP collection, JetStream, the event
writer, device facts and the active telemetry backend. The first milestone
is useful for existing observations before any new poll is enabled.

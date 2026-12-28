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
  agent under the active compiler and placement model (today, resolving each
  agent's profile from its host device and `agent_ids` before target
  expansion; once target placement lands, following per-device profile
  resolution and placement). Guard all profile and explicit-target mutations
  against active target limits or capacity (including pre-merge explicit plus
  query target counts today) and refuse any change that would trigger a
  profile refusal or lose existing interface or device coverage. Report
  source eligibility (distinguishing empty template input from conflicting
  OID definitions), displaced profiles or targets, query-matched count
  separately from effectively changed targets and unchanged explicit-target
  overrides, effective interval, estimated poll cost, conflicts and missing
  credentials while preserving existing interface polling.
- Expose read, catalog search, custom template creation (including vendor
  template materialization), preview and guarded profile or explicit-target
  configuration operations to authorized web, CLI and API clients through a
  shared domain service and authenticated HTTP JSON API, without in-place
  editing of existing shared templates.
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
adds no parallel poller, adds no persistent per-device overlay, separate
active diagnostic probe or in-place shared-template editing, and needs no
database of vendor-specific tables.

The pending [environmental metrics proposal](../add-device-environmental-snmp-metrics/proposal.md)
covers discovery of a curated sensor list; consume that evidence when
present. The pending [standard templates proposal](../add-standard-snmp-oid-templates/proposal.md)
defines fixed-UUID Standard seeding and **No OIDs** reporting, the pending
[plugin SNMP requirements proposal](../add-plugin-snmp-requirements/proposal.md)
defines `device_snmp_facts` and plugin template provenance, and the pending
[distributed SNMP target placement proposal](../distribute-snmp-targets-across-agents/proposal.md)
replaces agent-host profile resolution and whole-profile `TargetLimit`
refusals with per-device profile resolution, multi-profile agent placement,
redundancy and capacity accounting. This proposal generalizes device
selection and display across those shared resources. Before implementation,
reconcile this workflow with `distribute-snmp-targets-across-agents` and
older environmental device settings and UI tasks before archiving any of
them, with no second settings resource or dependency on a successful mapper
run.

This is a design proposal only, not an implementation, live network check,
deployment or approval of future implementation.

## Impact

Affects `snmp-checker`, `build-web-ui` and `srql`. Reuses active profile
resolution and target placement or ownership, explicit targets, template
seeding, scoped credentials, agent config delivery, SNMP collection,
JetStream, the event writer, device facts and the active telemetry backend.
The first milestone is useful for existing observations before any new poll
is enabled.

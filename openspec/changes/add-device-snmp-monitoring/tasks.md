## 1. Read existing observations

- [ ] 1.1 Reconcile the pending environmental discovery, plugin SNMP requirements and standard template proposals with the shared device workflow. Map every writer, reader and API permission.
- [ ] 1.2 Preserve the fixed-UUID seeding contract for Standard built-in templates, define presentation hints and fallback behavior, and define explicit materialization of unseeded vendor browsing entries into validated UUID-backed custom templates (scalar `.0` GET and indexed WALK) with no implicit seeding or automatic polling. Test built-in, vendor-materialized, plugin and operator templates across restarts and upgrades.
- [ ] 1.3 Verify raw index and base OID retention from GET and WALK through JetStream, EventWriter, `device_snmp_facts` and both telemetry stores. Keep interface identity exclusive to interface readings.
- [ ] 1.4 Expose facts (`in:snmp_facts`) and exact indexed history (`in:snmp_metrics`) via SRQL and a scoped readings API. Test restrictive filters, out-of-order delivery, denial, pagination and equal behavior on both backends.
- [ ] 1.5 Render the SNMP tab independently of Interfaces with scalar cards, grouped rows, freshness, raw values and history links. Verify text, units, enums, capacity and counter resets.

## 2. Discover and select

- [ ] 2.1 Implement authorized catalog search and candidate evidence operations using existing discovery evidence and `device_snmp_facts` (no separate active probe dispatch and no background probing on page view), plus API-backed materialization of unseeded vendor browsing entries into validated custom templates and arbitrary valid custom OID support.
- [ ] 2.2 Add shared preview for existing query profiles, empty-OID (`No OIDs`) query profiles, new scoped profiles and explicit `SNMPTarget` updates, covering owner, shared-profile impact, explicit-over-query merge precedence, poll cost, conflicts, missing prerequisites and actual profile interval.
- [ ] 2.3 Implement audited profile, template and explicit-target apply operations through the shared domain service and HTTP JSON API using existing config invalidation and shared OID-set deduplication. Prove that explicit targets carry forward interface polling, shared query profile edits disclose blast radius, and conflicting or unauthorized writes leave active polling intact.
- [ ] 2.4 Wire Device Details to those operations and show settings saved, configuration delivered and first-reading state separately. Cover viewer and operator permissions, repeated apply, empty-OID profile setup and agent reassignment.

## 3. Validate and document

- [ ] 3.1 Drive a synthetic NAS and a second vendor's device through the actual compiler, poller, writer, API and browser. Verify composite indexes, partial walks, unsupported OIDs, renamed rows, materialized vendor templates and preservation of interface charts.
- [ ] 3.2 Run focused remote Bazel checks, web quality and database lanes. Include Hegel properties and Criterion for Rust changes and Loom for concurrent state where applicable. Keep each new source file around 500 lines or fewer.
- [ ] 3.3 Document setup, Standard seeding versus vendor template materialization, profile and explicit-target precedence, empty-OID eligibility, troubleshooting, bounded polling costs and rollback via standard profile and target edits. Verify configuration and history remain readable after removing added templates or target OIDs.

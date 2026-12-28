# Design

## Follow one reading

1. On coordinator startup `BuiltinTemplateSeeder` seeds only missing
   Standard templates from `BuiltinTemplates.seeded/0` under fixed UUIDs
   (`is_builtin: true`, read-only to operators). Existing custom and plugin
   rows in `platform.snmp_oid_templates` keep their UUIDs and
   `plugin_package_id` provenance. Built-in vendor templates (Cisco,
   Juniper, Arista) remain an unseeded browsing catalog addressed by slug
   because several of their table-column entries omit `mode: "walk"` and
   cannot be attached directly to UUID-based `SNMPProfile.oid_template_ids`.
   To poll vendor candidates through a profile, an operator explicitly
   materializes a vendor browsing entry into a validated UUID-backed custom
   `SNMPOIDTemplate` (converting scalar `.0` OIDs to GET and indexed table
   columns to bounded WALK) or copies its OIDs into an explicit
   `SNMPTarget`'s `oid_configs`. Never implicitly seed vendor entries or
   enable automatic polling. Add optional display metadata to the catalog
   contract and supply built-in presentation defaults by stable template ID
   and base OID so an upgrade does not overwrite saved templates.
2. Device Details reads the resolved canonical device, effective polling
   profile and source (explicit target or query profile), polling agent,
   attached template IDs or target OIDs, credential availability, existing
   discovery evidence and recent `device_snmp_facts` observations. The
   profile editor at `/settings/snmp` remains the place for fleet changes.
   Loading the page causes no SNMP requests.
3. Suggest candidate groups from existing discovery evidence (such as
   `sysObjectID`, environmental discovery evidence when present and
   observed OIDs in `device_snmp_facts`) and report support and freshness
   from existing discovery evidence and ordinary polling. Let an operator
   search the authorized catalog (seeded Standard templates, custom and
   plugin database templates, and unseeded vendor browsing entries) by name,
   vendor, numeric OID or MIB symbol, clearly distinguishing attachable UUID
   templates from vendor browsing entries that require materialization and
   mode validation. A MIB or vendor entry defines a possible reading; only
   discovery evidence or an ordinary poll observation proves that a specific
   device exposed it. Unknown support never blocks configuring a valid
   custom numeric OID.
4. Preview the exact effective OID set, source eligibility, agent ownership,
   shared-profile impact, effective profile interval, walk limits,
   credential availability and poll cost before applying. Saving updates to
   an existing query profile (`oid_template_ids`), creating a new scoped
   query profile, or creating or updating an explicit `SNMPTarget` with
   `SNMPOIDConfig` rows flows through `DependencyNotifier` to invalidate
   affected agent configs. The embedded poller receives ordinary GET and
   bounded WALK definitions, including type, scale, delta, interval and row
   or walk-timeout limits. Report settings saved and pending agent delivery
   separately from first reading received.
5. The agent emits through the existing SNMP JetStream metric path.
   EventWriter updates current `platform.device_snmp_facts`, including text,
   and routes numeric history to the active telemetry store (CNPG or
   StarRocks, never both for one series). The device page reads the
   resulting rows.

## Ownership, eligibility and selection

Resolve the device's canonical UID and management or polling host before
preview. Reuse `SNMPCompiler` for query targets, explicit targets, priority
ordering, endpoint ownership (`target_ownership`) and `CredentialResolver`
precedence (device override, then credential rule, then target or profile
credential). Show the winning source and any shadowed profile. Require
profile management permission to materialize templates or mutate profiles
and targets, and device read scope to view status, candidates and readings.
Never return credential bytes or secret material.

Use only existing `SNMPProfile`, `SNMPOIDTemplate`, `SNMPTarget` and
`SNMPOIDConfig` resources. Do not introduce a persistent per-device overlay
resource, a preview-revision token lifecycle, a separate disable lifecycle
or a separate active diagnostic support-check operation.

Account for `SNMPCompiler`'s exact eligibility and target-merge rules so
preview and compilation always agree:

- **Empty-OID query profiles**: `SNMPCompiler.compile_query_targets/6` halts
  without compiling any query target when a profile's `oid_template_ids`
  resolve to zero non-conflicting OIDs (`query_oids?: false`), and
  `MissingOIDs` marks that profile **No OIDs**. Preview explicitly reports
  this ineligible state and directs first setup to attach a validated
  UUID-backed template to the profile, add an explicit `SNMPTarget` with
  `SNMPOIDConfig` rows, or create a new scoped profile.
- **Shared query profiles**: Attaching a template to an enabled query
  profile changes polling for every device matched by its `target_query`
  (or `in:devices` for `is_default`). Preview MUST display the shared
  profile's affected device count and polling agents before apply so fleet
  impact is explicit.
- **Explicit targets on an existing profile**: To add readings for a single
  device without changing other members of a shared query profile, create or
  update an explicit `SNMPTarget` and its `SNMPOIDConfig` rows on the
  effective profile. Because `SNMPCompiler.merge_targets/2` lets an explicit
  target supersede the query-derived target for the same normalized host,
  creating an explicit target from Device Details MUST carry forward the
  device's effective existing interface and standard OIDs alongside the new
  OIDs so interface polling is preserved unless explicitly edited.
- **New scoped query profiles**: To monitor a device or group with its own
  templates and cadence without altering a shared profile, create a higher-
  priority query profile targeting that device or group. Preview warns when
  a higher-priority profile shadows an existing profile and includes the
  existing interface templates by default so interface polling is preserved.
- **Unconfigured devices or missing prerequisites**: When no eligible
  profile matches the device, or when the device lacks a reachable polling
  host or usable credential, offer the existing profile and credential setup
  flow with the device preselected and identify the missing prerequisite
  without exposing secrets.

Preview and apply share the same compiler validation (`SNMPCompiler.compile_oids/1`
plus GET/WALK mode validation for scalars and table columns). Merge
identical OID definitions once, reject conflicting definitions (differing
name, data type, scale, delta or mode on the same canonical OID) with the
source of each conflict, and leave working configs intact on failure.
Existing `shared-oids/v1` deduplication (`SNMPCompiler.shared_oids_document/1`)
continues to key on each compiled target's effective OID list unchanged.
Templates share the profile's `poll_interval`; do not promise per-OID
schedules. Use existing config invalidation (`DependencyNotifier`) and audit
paths.

## Reading model

- A scalar uses its full instance OID (`.0`) with GET and an empty index
  (`""`). A walk retains the configured column base OID and the full
  relative index as a string. Use the configured prefix to reconstruct the
  instance OID exactly once.
- Group by device, table identity and full index. A drive and a pool can
  both have row 3. A nested sensor can have row 3.7. Neither is an ifIndex.
  Only known interface columns populate interface identity.
- Template presentation hints may specify group, label column, unit, scale,
  semantic type, enum labels and display precision. Resolve MIB defaults
  where appropriate. Allow plain numeric OIDs with no MIB. Use the exact
  index when a label is missing or repeated. Text stays text even if numeric
  in appearance. Preserve raw values and unknown enum codes.
- Current facts use the existing `device_snmp_facts` identity (`device_uid`,
  `oid`, `oid_index`). Join label observations within the same device, table
  and collection window. Never turn a stale label into current identity. A
  hardware change at an index starts a visible discontinuity when identity
  evidence changes. Do not claim durable part identity from row number
  alone.
- Chart gauges as levels and counters using existing reset-aware semantics.
  A decreasing free-space gauge stays a level even on a Counter64 wire.
  Decode states using the specific object's enum. Apply scale once. Keep
  storage units explicit. Derive bytes only from matching size and
  allocation-unit observations for the same row and sample window.

## API and presentation

Add authenticated device-scoped operations under `/api/devices/:uid/snmp`
(and reuse shared SNMP template, profile and target domain services) for
reading device SNMP status and facts, searching catalog candidates,
materializing an unseeded vendor browsing entry into a validated UUID-backed
custom template, previewing effective profile or target impact and applying
profile, template or explicit-target updates. Follow existing API
conventions for methods, pagination and error responses. Enforce the same
scope, RBAC permissions, narrow-scope registration where applicable,
validation and audit trail in domain services for web, CLI and API clients.
Return only authorized observations. Record actor, device and profile,
template or target changes without secret material.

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
unsupported, empty, permission-denied, timeout and truncated results. A
missing value must not render as zero. Retain prior data through a failed
poll. Surface only the remediation actions allowed to the viewer.

## Delivery and rollback

Ship read-only results for existing polls first, then catalog browsing,
vendor template materialization and preview, then profile and explicit-target
mutations. Existing profiles, templates, targets and agent config formats
keep their meaning. Roll back by editing the affected profile or explicit
target (detaching added templates or removing added `SNMPOIDConfig` rows) so
standard config invalidation recompiles affected targets; keep existing
history and facts readable. No new alert engine, no persistent per-device
overlay, no separate active diagnostic probe, no implicit vendor seeding or
automatic vendor polling, no arbitrary MIB downloads and no automatic
addition of every table row to a dashboard.

# Design

## Follow one reading

1. On coordinator startup `BuiltinTemplateSeeder` seeds only missing entries
   declared in `BuiltinTemplates.seeded/0` (currently the Standard templates
   and any other explicitly seeded product templates) under fixed UUIDs
   (`is_builtin: true`, read-only to operators), leaving existing rows and
   same-named operator templates untouched. Existing custom and plugin rows
   in `platform.snmp_oid_templates` keep their UUIDs and `plugin_package_id`
   provenance. Unseeded vendor browsing templates (such as Cisco, Juniper
   and Arista) remain a browsing catalog addressed by slug because several
   of their table-column entries omit `mode: "walk"` and cannot be attached
   directly to UUID-based `SNMPProfile.oid_template_ids`. Only unseeded
   browsing entries require conversion before profile attachment: an
   operator explicitly materializes a browsing entry into a validated
   UUID-backed custom `SNMPOIDTemplate` (scalar `.0` instances in GET mode
   and indexed table columns in bounded WALK mode) or copies its OIDs into
   an explicit `SNMPTarget`'s `oid_configs`. Never implicitly seed vendor
   browsing entries or enable automatic polling. Add optional display
   metadata to the catalog contract and supply built-in presentation
   defaults by stable template ID and base OID so an upgrade does not
   overwrite saved templates.
2. Device Details reads the resolved canonical device, the polling agent(s)
   and effective profile compiling that device under the active compiler or
   placement model (identifying whether the device is compiled via an
   explicit `SNMPTarget` or a query target), attached template IDs or target
   OIDs, credential availability, existing discovery evidence and recent
   `device_snmp_facts` observations. The profile editor at `/settings/snmp`
   remains the place for fleet changes. Loading the page causes no SNMP
   requests.
3. Suggest candidate groups from existing discovery evidence (such as
   `sysObjectID`, environmental discovery evidence when present and
   observed OIDs in `device_snmp_facts`) and report support and freshness
   from existing discovery evidence and ordinary polling. Let an operator
   search the authorized catalog (seeded product templates, custom and
   plugin database templates, and unseeded vendor browsing entries) by name,
   vendor, numeric OID or MIB symbol, clearly distinguishing attachable UUID
   templates from unseeded browsing entries that require conversion and mode
   validation. A MIB or vendor entry defines a possible reading; only
   discovery evidence or an ordinary poll observation proves that a specific
   device exposed it. Unknown support never blocks configuring a valid
   custom numeric OID.
4. Preview computes actual effective before-and-after compiled configs per
   eligible agent using the active compiler's profile-resolution, target-
   expansion, ownership or placement, limit or capacity, merge and
   credential-resolution rules. Preview shows source eligibility
   (distinguishing empty template input from conflicting OID definitions),
   owning agent(s), target-limit or capacity impact, displaced profiles or
   targets, query-matched count separately from effectively changed targets
   and unchanged explicit-target overrides, effective profile interval, walk
   limits, credential availability and poll cost before apply. The shared
   preview and apply boundary rejects any profile or explicit-target
   mutation that would trigger a target-limit refusal or lose existing
   device or interface polling coverage. Accepted updates to an existing
   profile (`oid_template_ids`), an explicit `SNMPTarget` with
   `SNMPOIDConfig` rows, or a new profile whose agent assignment preserves
   coverage flow through `DependencyNotifier` to invalidate affected agent
   configs. The embedded poller receives ordinary GET and bounded WALK
   definitions, including type, scale, delta, interval and row or
   walk-timeout limits. Report settings saved and pending agent delivery
   separately from first reading received.
5. The agent emits through the existing SNMP JetStream metric path.
   EventWriter updates current `platform.device_snmp_facts`, including text,
   and routes numeric history to the active telemetry store (CNPG or
   StarRocks, never both for one series). The device page reads the
   resulting rows.

## Ownership, eligibility and selection

Preview and apply MUST always follow the **active** SNMP compiler's profile
resolution, target expansion, ownership or placement, limit or capacity,
merge and credential-resolution rules by comparing actual effective
before-and-after compiled configs per eligible agent.

Under **today's current `SNMPCompiler`** (before the pending
`distribute-snmp-targets-across-agents` placement model lands), compilation
operates in two stages:

1. **Agent-host profile resolution (`fetch_profile/3`)**: Each polling agent
   resolves at most one enabled `SNMPProfile` using the device hosting the
   agent (`agent.device_uid`) and the profile's `agent_ids` gate: the
   highest-priority enabled targeting profile whose `agent_ids` is empty or
   includes `agent_id` and whose `target_query` matches `agent.device_uid`,
   or else the `is_default` profile (when `agent_ids` admits that agent).
   Under this current compiler, matching a remote monitored device's UID or
   attributes in a profile's `target_query` does NOT by itself assign any
   polling agent to that profile.
2. **Target limit, expansion and ownership (`compile_profile_targets/4`)**:
   After an agent resolves its winning profile, `TargetLimit.check/3` counts
   explicit targets with OIDs plus query-matched devices BEFORE
   `merge_targets/2` deduplication (`TargetLimit.count_targets/2`) and
   refuses the entire profile if the count exceeds `snmp_max_targets`.
   Otherwise the compiler determines endpoint ownership across eligible
   agents resolving that profile (`target_ownership`). It builds explicit
   and query targets for the agent, resolving credentials through
   `CredentialResolver`, then calls `merge_targets/2`. An explicit target
   takes precedence over a query target on the same normalized host.

**Reconciliation with `distribute-snmp-targets-across-agents`**: Before
implementation, reconcile this design with
`openspec/changes/distribute-snmp-targets-across-agents`. When that
placement capability is active, each device resolves directly to one profile
(not via the agent's host device), an agent may poll targets from multiple
profiles, profiles support `distribute` (`redundancy >= 1`) or `replicate`
owners, and per-agent capacity (`uncovered` / `under_replicated`) replaces
`TargetLimit` refusals. Because preview and apply delegate to the active
compiler/placement model rather than assuming one fixed assignment rule,
they remain accurate both under today's compiler and after placement lands.

Resolve the monitored device's canonical UID and management or polling host
before preview. Require profile management permission to create or
materialize custom templates or mutate profiles and targets, and device read
scope to view status, candidates and readings. Never return credential bytes
or secret material.

Use only existing `SNMPProfile`, `SNMPOIDTemplate`, `SNMPTarget` and
`SNMPOIDConfig` resources. Do not introduce a persistent per-device overlay
resource, a preview-revision token lifecycle, a separate disable lifecycle
or a separate active diagnostic support-check operation.

Account for the active compiler's eligibility, limit/capacity, assignment
and merge rules so preview and compilation always agree:

- **Guard every mutation against target limits and coverage loss**: At the
  shared preview and apply boundary, check **all** profile and explicit-
  target mutations (creating or updating an explicit `SNMPTarget`, editing
  an existing profile's `oid_template_ids`, or creating or updating a
  profile) against active target limits or placement capacity and compare
  before-and-after compiled agent configs. Under today's compiler,
  `TargetLimit.count_targets/2` adds emitting explicit targets to query-
  matched devices BEFORE `merge_targets/2` deduplication: adding an explicit
  `SNMPTarget` for an already-matched device on a query profile that is at
  `snmp_max_targets` increases the count by one and causes `SNMPCompiler` to
  refuse the entire profile, dropping every interface poll. Preview MUST
  surface this refusal and apply MUST reject any explicit-target or profile
  mutation that would exceed target limits or cause loss of existing
  coverage (such as unpolled devices, whole-profile refusals, displaced
  targets or newly `uncovered` targets under placement). This device-scoped
  workflow MUST NOT edit existing `SNMPOIDTemplate` records in place
  (modifying a template shared by multiple profiles can remove interface
  OIDs from another profile outside the device-scoped guard and rollback
  model); instead it only creates new validated UUID-backed custom
  templates (including materialized vendor entries) and attaches them
  through guarded profile updates or copies OIDs into explicit targets.
- **Default to the existing effective profile or explicit target when a new
  profile cannot preserve coverage**: Under today's agent-host compiler, a
  newly created higher-priority profile matching only a remote device (such
  as a NAS) receives no polling agent unless an agent host also resolves it,
  while matching an agent host can displace that agent's existing profile
  and drop unrelated devices' interface and SNMP polling. Under placement,
  a new profile can still fail eligibility or exhaust agent capacity.
  Device Details MUST default to the existing effective profile or a
  limit-checked explicit `SNMPTarget` on it whenever a proposed new profile
  would have no owning agent or would lose coverage. Allow creating a new
  profile only when before-and-after per-agent preview proves eligible
  agent(s) cover it without dropping existing targets or interface polling.
- **Empty template input (`No OIDs`) versus conflicting OID definitions**:
  `SNMPCompiler.compile_query_targets/6` emits zero query targets whenever
  `compiled_oids == []`, which happens for two distinct reasons that preview
  MUST separate:
  1. **Empty template input (`MissingOIDs` / No OIDs)**:
     `load_template_oids/2` returns `{:ok, []}`. For an enabled profile
     with a normalized target query, `MissingOIDs.missing?/2` is true
     for that empty list. Preview reports **No OIDs**
     and directs first setup to attach a validated UUID-backed template to
     that profile or add a limit-checked explicit `SNMPTarget` on it.
  2. **Conflicting template OID definitions (`ambiguous_oid`)**:
     `load_template_oids/2` returns `{:ok, oids}` with a non-empty list (so
     `MissingOIDs.missing?/2` is false and the profile is NOT marked
     **No OIDs**), but `compile_template_oids/3` rejects a canonical OID
     with different compiled definitions and returns `compiled_oids = []`.
     Preview retains the ID and name of each source template alongside
     its definitions before `load_template_oids/2` flattens them. The
     message from `template_oid_conflict/2` deduplicates counter names
     and cannot identify both templates when names match. Use the
     canonical OID to show the sources and differing fields so the
     operator can resolve the conflict. Keep source IDs out of the
     compiled maps used for equality and deduplication.
- **Shared query profiles and matched vs. effective impact**: Attaching a
  template to an enabled query profile changes compiled OIDs only for
  matched query targets that are not superseded by an explicit `SNMPTarget`
  on the same host (and that have a reachable polling host, usable
  credential and eligible agent capacity). Because `merge_targets/2` lets
  explicit targets supersede query targets and retain their own copied OIDs,
  preview MUST separate: (a) total devices matching `target_query`, (b)
  devices whose effective compiled config actually changes across eligible
  agents, (c) matched devices overridden by an explicit `SNMPTarget` that
  will remain unchanged, and (d) ineligible, uncovered or skipped devices
  (missing host, missing credential, target-limit refusal or capacity
  exhaustion).
- **Explicit targets on an existing effective profile**: To add readings for
  a single device without changing other devices on a shared query profile,
  create or update an explicit `SNMPTarget` and its `SNMPOIDConfig` rows on
  the effective profile, subject to the shared target-limit and coverage
  guard above. Because `merge_targets/2` causes that explicit target to
  supersede the query target on the same host, creating a new explicit
  target from Device Details MUST seed and carry forward the device's
  effective existing interface and standard OIDs alongside the newly
  requested OIDs so interface polling is preserved unless explicitly
  removed. Disclose that an explicit target overrides query-profile template
  inheritance for that host until the explicit target is removed.
- **Unconfigured devices or missing prerequisites**: When no eligible
  profile covers the device under the active assignment model, or when the
  device lacks a reachable polling host or usable credential, show which
  agents and profiles currently exist, direct first setup through the
  existing profile and credential setup flow with the device preselected,
  and identify every missing prerequisite without exposing secrets.

Preview and apply share the same compiler validation (`SNMPCompiler.compile_oids/1`
plus GET/WALK mode validation for scalars and table columns, target-limit or
capacity checks, and before-and-after coverage checks). Merge identical OID
definitions once. For a canonical OID, compare the complete compiled maps,
including name, data type, scale, delta, mode and the effective WALK bounds
(`max_rows` and `walk_timeout_seconds` when present). Reject conflicting
definitions, report each source and leave working configs intact on failure.
Existing `shared-oids/v1` deduplication
(`SNMPCompiler.shared_oids_document/1`) continues to key on each compiled
target's effective OID list unchanged. Templates share the profile's
`poll_interval`; do not promise per-OID schedules. Use existing config
invalidation (`DependencyNotifier`) and audit paths.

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
creating a validated UUID-backed custom template (from an unseeded vendor
browsing entry or custom numeric OIDs), previewing before-and-after
effective per-agent compiled impact and applying guarded profile or
explicit-target updates. Do not expose in-place editing of existing shared
templates through this workflow. A guarded profile update can attach an
existing template by UUID or a newly created custom template. Fleet
template editing remains at `/settings/snmp`. Follow existing
API conventions for methods, pagination and error responses. Enforce the
same scope, RBAC permissions, narrow-scope registration where applicable,
validation and audit trail in domain services for web, CLI and API clients.
Return only authorized observations. Record actor, device, custom template
creation and profile or target changes without secret material.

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
vendor template materialization and before-and-after per-agent preview, then
guarded profile and explicit-target mutations. Existing profiles, templates,
targets and agent config formats keep their meaning.

Rollback MUST restore the device's original polling source based on whether
the setup created a new resource or modified a pre-existing one:

- **Newly created explicit `SNMPTarget`**: Remove (destroy) the newly
  created explicit target rather than leaving copied interface OIDs behind,
  so `merge_targets/2` stops suppressing the profile's query target and
  future profile template updates reach the device again.
- **Newly created `SNMPProfile`**: Disable or remove the newly created
  profile rather than leaving it enabled with empty `oid_template_ids`
  (**No OIDs**), so affected agents or placement revert to the original
  profile.
- **Pre-existing `SNMPProfile` or pre-existing explicit `SNMPTarget`**:
  Revert only the newly added `oid_template_ids` or `SNMPOIDConfig` rows so
  pre-existing polling definitions stay intact. Because this workflow never
  edits existing `SNMPOIDTemplate` records in place, detaching a newly
  created or newly attached template ID from the profile restores the
  previous polling configuration without altering shared templates.

In every rollback case, let standard `DependencyNotifier` config
invalidation recompile affected agents and keep existing `device_snmp_facts`
and telemetry history readable. No new alert engine, no persistent
per-device overlay, no separate active diagnostic probe, no in-place
shared-template editing, no implicit vendor seeding or automatic vendor
polling, no arbitrary MIB downloads and no automatic addition of every table
row to a dashboard.

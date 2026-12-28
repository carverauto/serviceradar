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
2. Device Details reads the resolved canonical device, the polling agent and
   effective profile that actually compile that device (identifying whether
   the device is compiled via an explicit `SNMPTarget` or a query target),
   attached template IDs or target OIDs, credential availability, existing
   discovery evidence and recent `device_snmp_facts` observations. The
   profile editor at `/settings/snmp` remains the place for fleet changes.
   Loading the page causes no SNMP requests.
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
   eligible agent (resolving each agent's single winning profile from the
   agent host device before expanding targets, applying `merge_targets/2`
   and running endpoint ownership and credential resolution). Preview shows
   source eligibility, owning agent, displaced profiles or targets,
   query-matched count separately from effectively changed targets and
   unchanged explicit-target overrides, effective profile interval, walk
   limits, credential availability and poll cost before apply. Saving
   updates to an existing profile (`oid_template_ids`), creating or updating
   an explicit `SNMPTarget` with `SNMPOIDConfig` rows, or creating a new
   profile whose agent assignment preserves coverage flows through
   `DependencyNotifier` to invalidate affected agent configs. The embedded
   poller receives ordinary GET and bounded WALK definitions, including
   type, scale, delta, interval and row or walk-timeout limits. Report
   settings saved and pending agent delivery separately from first reading
   received.
5. The agent emits through the existing SNMP JetStream metric path.
   EventWriter updates current `platform.device_snmp_facts`, including text,
   and routes numeric history to the active telemetry store (CNPG or
   StarRocks, never both for one series). The device page reads the
   resulting rows.

## Ownership, eligibility and selection

`SNMPCompiler` operates in two distinct stages, and preview MUST model both
faithfully by comparing actual effective before-and-after compiled configs
per eligible agent:

1. **Agent profile resolution (`fetch_profile/3`)**: Each polling agent
   resolves at most one enabled `SNMPProfile` using the device hosting the
   agent (`agent.device_uid`) and the profile's `agent_ids` gate: the
   highest-priority enabled targeting profile whose `agent_ids` is empty or
   includes `agent_id` and whose `target_query` matches `agent.device_uid`,
   or else the `is_default` profile (when `agent_ids` admits that agent).
   Matching the remote monitored device's UID or attributes in a profile's
   `target_query` does NOT by itself assign any polling agent to that
   profile.
2. **Target expansion and ownership (`compile_profile_targets/4`)**: Only
   after an agent resolves its winning profile does the compiler expand that
   profile's explicit `SNMPTarget` rows and query-matched devices, merge
   them with `merge_targets/2` (explicit target supersedes query target on
   the same normalized host), shard endpoint ownership across the pool of
   eligible agents resolving that same profile (`target_ownership`), and
   resolve credentials via `CredentialResolver` (device override, then
   credential rule, then target or profile credential).

Resolve the monitored device's canonical UID and management or polling host
before preview. Require profile management permission to materialize
templates or mutate profiles and targets, and device read scope to view
status, candidates and readings. Never return credential bytes or secret
material.

Use only existing `SNMPProfile`, `SNMPOIDTemplate`, `SNMPTarget` and
`SNMPOIDConfig` resources. Do not introduce a persistent per-device overlay
resource, a preview-revision token lifecycle, a separate disable lifecycle
or a separate active diagnostic support-check operation.

Account for `SNMPCompiler`'s exact eligibility, agent-assignment and
target-merge rules so preview and compilation always agree:

- **Default to the existing effective profile or explicit target**: Because
  each agent resolves one profile from its own host device, a newly created
  higher-priority profile whose `target_query` matches only a remote device
  (such as a NAS) receives no polling agent unless an agent host also
  resolves it; conversely, matching an agent host can displace that agent's
  existing profile and drop unrelated devices' interface and SNMP polling.
  Therefore, Device Details MUST default to editing the existing effective
  profile already resolved by an eligible agent (attaching templates to that
  profile or managing an explicit `SNMPTarget` on it). Allow creating a new
  profile only when before-and-after per-agent preview proves an eligible
  agent resolves it without losing coverage (for example, pinned to a
  dedicated agent via `agent_ids`, or with displaced targets preserved on
  remaining eligible agents). Whenever a proposed new profile would have no
  polling agent or would displace existing targets or interface polling,
  preview MUST show the exact before-and-after agent diff and direct the
  operator to the existing effective profile or explicit target instead.
- **Empty-OID query profiles**: `SNMPCompiler.compile_query_targets/6` halts
  without compiling any query target when a profile's `oid_template_ids`
  resolve to zero non-conflicting OIDs (`query_oids?: false`), and
  `MissingOIDs` marks that profile **No OIDs**. When an eligible agent
  resolves an enabled query profile with no OIDs (and the device has no
  emitting explicit target), preview explicitly reports this ineligible
  state and directs first setup to attach a validated UUID-backed template
  to that resolved profile or add an explicit `SNMPTarget` with
  `SNMPOIDConfig` rows on it.
- **Shared query profiles and matched vs. effective impact**: Attaching a
  template to an enabled query profile changes compiled OIDs only for
  matched query targets that are not superseded by an explicit `SNMPTarget`
  on the same host (and that have a reachable polling host, usable
  credential and an eligible agent not refused by target limits). Because
  `merge_targets/2` lets explicit targets supersede query targets and retain
  their own copied OIDs, preview MUST separate: (a) total devices matching
  `target_query`, (b) devices whose effective compiled config actually
  changes across eligible agents, (c) matched devices overridden by an
  explicit `SNMPTarget` that will remain unchanged, and (d) ineligible or
  skipped devices (missing host, missing credential or target-limit
  refusal).
- **Explicit targets on an existing effective profile**: To add readings for
  a single device without changing other devices on a shared query profile,
  create or update an explicit `SNMPTarget` and its `SNMPOIDConfig` rows on
  the effective profile already resolved by an eligible agent. Because
  `merge_targets/2` causes that explicit target to supersede the query
  target on the same host, creating a new explicit target from Device
  Details MUST seed and carry forward the device's effective existing
  interface and standard OIDs alongside the newly requested OIDs so
  interface polling is preserved unless explicitly removed. Disclose that an
  explicit target overrides query-profile template inheritance for that host
  until the explicit target is removed.
- **Unconfigured devices or missing prerequisites**: When no eligible agent
  resolves an enabled profile covering the device, or when the device lacks
  a reachable polling host or usable credential, show which agents and
  profiles currently exist, direct first setup through the existing profile
  and credential setup flow with the device preselected, and identify every
  missing prerequisite without exposing secrets.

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
custom template, previewing before-and-after effective per-agent compiled
impact and applying profile, template or explicit-target updates. Follow
existing API conventions for methods, pagination and error responses.
Enforce the same scope, RBAC permissions, narrow-scope registration where
applicable, validation and audit trail in domain services for web, CLI and
API clients. Return only authorized observations. Record actor, device and
profile, template or target changes without secret material.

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
profile and explicit-target mutations. Existing profiles, templates, targets
and agent config formats keep their meaning.

Rollback MUST restore the device's original polling source based on whether
the setup created a new resource or modified a pre-existing one:

- **Newly created explicit `SNMPTarget`**: Remove (destroy) the newly
  created explicit target rather than leaving copied interface OIDs behind,
  so `merge_targets/2` stops suppressing the profile's query target and
  future profile template updates reach the device again.
- **Newly created `SNMPProfile`**: Disable or remove the newly created
  profile rather than leaving it enabled with empty `oid_template_ids`
  (**No OIDs**), so affected agents revert to resolving their original
  profile.
- **Pre-existing `SNMPProfile` or pre-existing explicit `SNMPTarget`**:
  Revert only the newly added `oid_template_ids` or `SNMPOIDConfig` rows so
  pre-existing polling definitions stay intact.

In every rollback case, let standard `DependencyNotifier` config
invalidation recompile affected agents and keep existing `device_snmp_facts`
and telemetry history readable. No new alert engine, no persistent
per-device overlay, no separate active diagnostic probe, no implicit vendor
seeding or automatic vendor polling, no arbitrary MIB downloads and no
automatic addition of every table row to a dashboard.

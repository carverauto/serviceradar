## Decisions

### Store the selection separately from its result

Keep manual entries as MapperSeed rows. Reserve `seed_query` in MapperJob's
existing options map. Validate writes on the resource, preserve unrelated
options, remove the key for blank input and strip it before the options
reach an agent. Never replace the operator's list with the results of a
preview or a run. Validate the editor submission before changing existing
seeds or controller bindings.

### Share one resolver between preview and execution

Use SRQLTargetQuery and the same paged SRQLInputResolver used by the NetPerf
selector. Default a filter without an entity to devices. Authorize preview
through the existing discovery settings scope. Resolve all pages in UID
order. Load live devices by UID in batches. For agent rows, batch load the
current Infrastructure.Agent by UID and use its device_uid association.
A collector that reports a device does not thereby select it. Do not
substitute a gateway address, an agent source address or an arbitrary alias.

Check device partition, lifecycle, usable primary address and unambiguous
ownership. Exclude superseded agents, missing links and ineligible devices
with a reason. Deduplicate literal IPs by parsed address, preserve manual
entry order and existing CIDR and hostname semantics, and order additional
addresses deterministically. Preview counts refer to seed entries before
CIDR expansion or recursive discovery. Show a bounded sample with matched,
skipped and duplicate counts. Avoid materializing whole device records or
issuing a query per row. Refuse oversized commands before dispatch and
report how to narrow the query. Never silently truncate.

### Give each job one scheduler

The existing Go scheduler captures the initial seeds when it creates a
ticker and starts a run when configuration loads. Compiling query results
into that configuration would leave stale targets or restart unrelated
jobs when membership changes.

For a saved, enabled job with a query, deliver a named command-only mapper
configuration with its local timer disabled. Use core's durable Oban
scheduling pattern, keyed by job ID, to resolve the selection when due.
Reload the job before each dispatch. Reconcile scheduling on create, edit,
disable, delete and restart. Prevent duplicate schedules. Preserve the
configured interval and ensure a failed or empty run does not stop the next
one. Restore normal local scheduling when the query is removed. Leave
manual-only jobs on their existing agent timers.

Run now and scheduled runs use the same resolver, then send one nonempty
seed override through AgentCommandBus.run_mapper_job to the assigned
collector or one eligible collector in the partition. Keep the normal
mapper profile, mode, credential rules and fallback, and recursion controls.
The command carries addresses only in its seed list. Configuration still
owns per-target credentials. Check compiled credentials for the selected
addresses, including device overrides. Sweep promotion already supplies
an explicit override and must continue to run only its promoted addresses.

### Handle an empty result separately from a failed query

An empty, successful selection still runs any manual seeds. With no seeds,
report no matches and send no command. The existing agent treats an empty
override as a request for the configured seeds. On query, page, lookup or
dispatch failure, surface an actionable error for the job, do not start
a partial run and do not reuse an earlier result. A dispatch acknowledgement
does not prove discovery succeeded. Preserve terminal result handling.

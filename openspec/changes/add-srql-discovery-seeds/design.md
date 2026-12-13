## Decisions

### Store the selection separately from its result

Keep manual entries as MapperSeed rows. Reserve `seed_query` in MapperJob's
existing options map. Validate writes on the resource, preserve unrelated
options, remove the key for blank input and strip it before the options
reach an agent. Reject a selector with more than one entity. Use intervals that
both core and the collector can parse. Refuse to clear the selector of an
enabled job that has no manual IP address or network, because the collector
rejects its whole configuration when an enabled job has no seeds. Apply the
same check and the collector's interval, timeout, concurrency and retry rules
when a paused job without a selector is enabled again. Local intervals may be
any positive Go duration. Check the same settings on a query job, whose interval
must also be whole seconds because core schedules it. Show only validation messages when a save fails. Reconcile
manual seeds by value so that an unchanged entry keeps its row. Seed rows carry
no position, so keep the submitted order in the reserved `seed_order` option and
strip it before the options reach an agent. It only orders existing rows. Never replace the operator's list with the results of a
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
ownership. Exclude superseded agents, missing links, inactive devices and other
ineligible devices with a reason, even when the query asks for inactive ones.
A broadcast address of a subnet known for the device is not usable. A failed
subnet lookup stops the selection. Check ownership once for the whole selection. Deduplicate literal IPs by parsed address, preserve manual
entry order and existing CIDR and hostname semantics, and order additional
addresses deterministically. Preview counts refer to seed entries before
CIDR expansion or recursive discovery. Show a bounded sample with matched,
skipped and duplicate counts. Avoid materializing whole device records or
issuing a query per row. Refuse oversized commands before dispatch and
report how to narrow the query. Never silently truncate.
The collector returns the seeds with the job and discovery identifiers in its
result, and the gateway reports a result above 64 KiB as a failure. Apply that
encoded limit to the distinct union of manual and matched seeds in preview, on
save and before each dispatch. Apply it only after ownership checks and
deduplication, so that excluded addresses never count. Compiling credentials reads
a shared query once and applies the same limit to each job's own union. A save is rejected when its query cannot be read.
The job resource applies this check when a query or its partition is saved and
when a query job is enabled, so a direct write and the list toggle cannot skip
it. The editor passes its submitted list, and the query is read once. An update
locks the stored job and is refused when an execution setting differs from the
record it was built from. An update that checked a selection is also refused
when the manual list it read has changed. An editor save compares the manual
list and the controller revisions that it loaded. Run status is not compared, so
a background run does not block a save.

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
one. Count run slots from the timer's creation, so that the time a dispatch
takes does not move later runs. Skip a slot that passes during a dispatch.
Restore normal local scheduling when the query is removed. Leave
manual-only jobs on their existing agent timers.

Run now and scheduled runs use the same resolver, then send one nonempty
seed override through AgentCommandBus.run_mapper_job to the assigned
collector or one eligible collector in the partition. Keep the normal
mapper profile, mode, credential rules and fallback, and recursion controls.
The command carries addresses only in its seed list. Configuration still
owns per-target credentials. Check compiled credentials for the selected
addresses, including device overrides. Key them by the collector's spelling of
the address. Compare stored addresses by value when checking ownership of a
selected address, and exclude an address held by more than one device.
Controller bindings keep their exact text lookup. An API-only run adds no SNMP
credentials for its selected devices. Before the configuration is refreshed,
recheck the job, its selector, its manual seeds and every setting that affects
execution. Read that job again after the configuration is generated and before
it is delivered. Compare the ordered controller bindings of both types by their
non-secret fields and update time as well. If anything changed, refuse the run.
Compile a run's configuration privately and never store it in the shared cache.
Drop the collector's cached entry before delivery, so that its next poll
compiles the current configuration. Record credential use and deliveries only
when the session reports that it sent the configuration. An older gateway's
plain answer does not say whether it sent one, so record nothing for it. Write
the recorded credential uses in batches, not one statement for each device. Record
a refused or failed credential resolution at once. Run now dispatches outside a
transaction, so a later failure keeps these records. Ordinary polls keep
their accounting. Sweep promotion already supplies an explicit override and must
continue to run only its promoted addresses. Measure its cooldown for a query
job with the interval parser that schedules the job.

Push the resolved configuration to one authenticated control session and send
the command to that same session. Refuse the run if the session changed. Do not
skip the push because of a stored acknowledgement, which can predate a later
delivery. The session skips the version that the agent reports as running, but
sends a run's configuration again while a push is unacknowledged. It reports
the delivery without waiting for core to record the push. Ordinary
pushes still do not repeat an unacknowledged version until the agent reports
another one. An agent can apply the mapper section of a version whose commit is
deferred. Its polls then request the full configuration, because an unchanged
answer can also mean that core is unavailable. An unchanged or failed answer
leaves the mapper section as it is. A run that names the committed section
restores it from the retained configuration, because the session does not send
the reported version again. Look
up an assigned collector by its partition and ID.
Read the fleet only for an unassigned job, and stop at the first live match.
Name a missing mapper capability or an unavailable registry instead of calling
the collector offline. A registry that answers with no session is available. No
answer from any registry host is not, including when it stops answering just
before the command is sent.

Pair the two messages with the mapper section's `config_hash`, which the
collector already tracks. The command names the hash of the configuration its
seeds were resolved with. The collector starts the run in stream order and
refuses it when another mapper configuration is active. Core sends one
configuration and command pair per collector at a time. A command without a
hash, such as a manual run or a sweep promotion, is not checked.

A confirmed alias can change who owns a seed. Match it to manual seeds by
address value, and treat every SNMP job with a query as affected.

### Refresh target credentials without restarting schedules

The per-target credentials in a collector's configuration follow query
membership. An ordinary compile evaluates the query so that it produces the
same credentials as a dispatch. Omitting them there would alternate two
configurations and could strip one job's credentials between another job's
refresh and its command. When only per-target credentials differ, the existing
collector adopts the new job definitions in place. Timers keep their deadlines
and nothing starts early. Each run builds its parameters from the current
definitions, and queued or running work keeps the parameters it started with.
Compile jobs, manual seeds and controllers in a stable order so that row order
is never a difference. Any other difference still restarts the engine. An agent without this refresh
restarts its mapper engine when the credentials change.

### Handle an empty result separately from a failed query

An empty, successful selection still runs any manual seeds. With no seeds,
report no matches and send no command. The existing agent treats an empty
override as a request for the configured seeds. On query, page, lookup or
dispatch failure, surface an actionable error for the job, do not start
a partial run and do not reuse an earlier result. Do not record a run time for
a run that was not dispatched, because sweep promotion measures its cooldown
from it. A dispatch acknowledgement
does not prove discovery succeeded. Preserve terminal result handling.

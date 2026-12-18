# Hosted exposure interoperability check

The coordinator owns provisioning, exact-tree hosted execution, observer,
teardown, release and final schema-drop verification.

## Activation

Run the existing canonical hosted Core Integration owner with the existing
ExposureAssessmentTransitionsDbTest source and its NATS runfile. Select the
`live_warehouse` ExUnit tag (or the named test "live warehouse reconciliation
retains repairs through loss, upgrades and queued traffic") in that owner.
Forward these environment variables through the hosted runner into the test
action; never put their values in committed configuration:

- `EXPOSURE_LIVE_WAREHOUSE=1`
- `EXPOSURE_LIVE_DATABASE=exposure_reconcile_<32 lowercase hex characters>`
- `EXPOSURE_LIVE_FE_HTTP`: reachable FE HTTP origin, with BE redirects reachable
- `EXPOSURE_LIVE_MYSQL_HOST` and `EXPOSURE_LIVE_MYSQL_PORT`
- `EXPOSURE_LIVE_USER` and `EXPOSURE_LIVE_PASSWORD`

Use a never-used, uniquely owned scratch database and restricted identity for
every hosted execution, including retries; never reuse an earlier run's database
or the shared parity schema. StarRocks retains Stream Load labels across TRUNCATE,
and labels are unique within a database. Fresh CNPG runs can repeat source
sequences and deterministic load labels, so empty tables do not establish fresh
isolation. The coordinator must provision a new unique database for each run.
Provision the exposure tables using the actual
0032 through 0035 warehouse migrations with the scratch database qualifier.
The test does not create databases or run migrations. All five exposure tables
must initially be empty. Standard SERVICERADAR_STARROCKS_* startup variables
must remain unset/disabled: the test starts its own MySQL pool and temporarily
sets the production database qualifier only inside this serial test.

Without EXPOSURE_LIVE_WAREHOUSE the scenario is explicitly skipped, not a live
pass. Any supplied value other than 1 fails. Missing connection variables,
invalid schema names, an existing application MySQL pool, inaccessible or
nonempty tables fail before publication. The default mock tests do not read
these dedicated connection variables.

## Behavioral oracle

The scenario uses synthetic assessment helpers, real CNPG source functions,
the existing disposable JetStream broker, production snapshot workers and
processors, real Stream Load and the production MySQL query client. There are
no substituted warehouse queries, HTTP responses or production exports.
Dimension ingestion reads the selected outbox sequences from retained JetStream
messages and requires every selected sequence to be present. Core subscription
delivery counts are not used as evidence of retention: failed publishes can
reach subscribers, and deduplicated PubAcks need not produce another delivery.
The assigned CVE repair is verified immediately after ingestion and before
publishing newer queued content.

It asserts:

1. Snapshot publication/consumption completes, a fact exists in MySQL, and a
   subsequent comparison is required for scoped readiness.
2. Actual fact deletion leaves zero rows, blocks readiness, admits replacement
   publication and becomes ready after a newer snapshot and comparison.
3. Transactional owner-authorized trigger bypass changes current attributes
   while replay stays unchanged; reconciliation assigns a fresh sequence and
   retains a repair until real warehouse confirmation.
4. A missing V1 package produces a durable repair. Real relay PubAck is followed
   by deliberate consumer loss; upgrading to V2 removes V1 from current snapshot
   references. Reconciliation re-enqueues V1 and real dimension ingestion allows
   verification and eventual readiness.
5. A confirmed CVE repair can settle after new EPSS content is published while
   that newer outbox row remains queued.
6. An old comparison blocks scoped readiness. Disabled StarRocks returns
   starrocks_required while the CNPG assessment remains readable.

7. A real full snapshot and comparisons establish deployment readiness. A later
   scoped repair requires a comparison after its completion and restores global
   readiness without replacing the baseline. Another device's mismatch remains
   blocking; stale fleet enumeration also remains blocking.
8. Alternating CNPG-only and warehouse-only scopes fill a 500-item union page.
   A resumed job reaches the remaining fact-only u32 maximum ordinal, then
   terminates. Lifecycle-only warehouse scopes and exact job counts are checked.
9. Synthetic sequence-40 snapshot pages and sequence-41 live resolutions traverse
   retained JetStream messages and real Stream Load in both orders. MySQL must
   retain resolved sequence 41 before finalization, and accept sequence 42 after
   completion without reopening the generation.
10. Daily terminal compaction excludes recent resolutions and the exact cutoff,
    clears eligible resolved and retired payloads, and retains permanent markers.
    The durable cutoff advances to simulate age without waiting seven days.
    Repair verification accepts canonical compaction and rejects altered
    transaction markers or noncanonical payload. An older active delivery loses;
    a snapshot replays the same terminal publication without creating a repair.
    A delayed compaction load loses to a newer active transition.
11. A legacy repair obligation defers compaction of 1001 synthetic facts. After
    removing that test-owned obligation, the first 1000-row page succeeds. Invalid
    synthetic HTTP credentials cause the warehouse to return an actual HTTP 401
    for the next page. The successful-page cursor and original cutoff remain
    durable, and restoring the credentials lets retry clear the final row.

The separate controlled-response test covers filtered-load cursor recovery;
the live HTTP 401 case does not establish real warehouse filtered-row behavior.

The finite paging fixture is a functional boundary check, not fleet throughput
proof. Task 1.6 and the fleet reconciliation gate remain open. These assertions
require a fresh coordinator-owned hosted run; their presence is not pass evidence.

## Cleanup and result collection

The existing broker helper awaits nats-server exit. The publisher task is shut
down even on assertion failure. The supervised MySQL pool and load supervisor
are owned by ExUnit. Existing unboxed source cleanup removes assessment,
dictionary, outbox, reconciliation, generation, delivery-journal and job rows.
The global-readiness fixture restores pre-existing comparison metadata and
removes its newly created generations and jobs in the exclusive serial owner lane. The live
scenario truncates and re-queries all five initially empty, exclusively owned
warehouse tables, allowing up to five seconds for each zero-row result to
become visible, with a failing assertion at the deadline. The restricted test identity therefore needs TRUNCATE
permission on these scratch tables. Each table cleanup is attempted even if
another fails. Scenario and cleanup errors are collected separately and raised
together through ExUnit.MultiError, preserving their original stacktraces.
Pending finalizer repairs still fail the scenario. Before cleanup, that failure
reports up to five synthetic fact obligations, their current severity/KEV,
decoded retained publications, actual warehouse rows and up to twenty queued
transition sequences per fact. Connection configuration and raw query errors
are excluded; diagnostic failure does not replace the finalization failure.
The coordinator must still drop and verify absence of the scratch schema, including when preflight or cleanup fails.

## Compaction capacity (Decision 26)

The approved workload and measured results are owned by
[Decision 26](../openspec/changes/add-srql-exposure-intelligence/design.md#decision-26-define-the-maintenance-capacity-workload).

The explicit target `//elixir/serviceradar_core:exposure_compaction_capacity`
measures the production compactor with a real Oban Basic-engine queue. Run it
alone on a fresh `serial_2` clone through the same canonical hosted Core
Integration lifecycle (including its observer, teardown and generation release).
Select this target for both precompilation and test execution instead of the
ordinary lane suites. Do not run it beside or after the ordinary `serial_2`
suite: the Oban stager needs an otherwise idle scratch database. The target is
manual and is not part of ordinary PR CI.

Supply all `EXPOSURE_LIVE_*` variables above, plus
`EXPOSURE_CAPACITY_PROFILE=smoke` or `fleet`. Missing or other values fail.
Each run still needs a never-used, empty warehouse schema provisioned from the
actual migrations. The restricted identity additionally needs `INSERT` for
synthetic fixture construction. No source assessments or deployment exports are
copied. SQL generates the initial warehouse state outside the measured interval;
the test does not claim transition publication or ingestion throughput.

| Profile | Hosts | Active facts | Old terminal facts | Recent terminal controls |
| --- | --- | --- | --- | --- |
| smoke | 200 | 500,000 | 10,000 | 200 |
| fleet | 20,000 | 50,000,000 | 1,000,000 | 20,000 |

Both profiles cover 50,000 synthetic CVE ordinals. Each host has 2,500 active
facts, 50 old terminal facts split between resolved and retired, and one recent
resolved fact. The smoke profile exercises real scheduler resumption and the
whole result oracle; it is not fleet-scale proof.

The named test queue uses maintenance's concurrency of two, the real database
peer and the default stager. It does not call `perform/1` or drain jobs inline.
Elapsed time starts before enqueue and includes snoozes, queue scheduling and
the independent storage verification. Fixture preparation is reported separately.
At fifteen minutes an unfinished job fails and is cancelled before cleanup.

`EXPOSURE_COMPACTION_CAPACITY` reports the selected profile, setup and worker
durations, remaining rows and actual snooze count. A successful job is only an
intermediate result: `EXPOSURE_COMPACTION_CAPACITY_VERIFIED` requires exact row
counts and zero violations across every row. The oracle reconstructs expected
identities and publication markers from primary keys, requires unchanged active
and recent rows, and checks the complete canonical terminal payload. The final
elapsed time must still fit within fifteen minutes. An absent verification line,
failure, timeout or skipped execution is not a passing measurement.

Read the test verdict and canonical cleanup statuses, then remove and verify
absence of the external warehouse schema and its grants. A passed compaction
run does not close reconciliation, snapshot, arbitrary terminal-backlog or
concurrent-ingestion capacity gates.

Collect the actual named test result and canonical suite/observer/teardown/
release statuses. A compile/setup failure is not behavioral proof. Fresh hosted
execution of the source tree under review is required before claiming a pass.

## Daily reconciliation capacity

The manual target `//elixir/serviceradar_core:exposure_reconciliation_capacity`
measures the production fleet enumerator and per-device comparison workers. Run
it alone on a fresh canonical `serial_2` clone and a never-used warehouse schema,
with the same `EXPOSURE_LIVE_*` inputs and `EXPOSURE_CAPACITY_PROFILE` selector as
the compaction target. Keep the canonical observer, teardown and generation
release. The ordinary integration lane does not select this manual benchmark.

The warehouse identity must also support the negative control's `UPDATE` on
`exposure_facts`. The disposable CNPG clone's identity must be able to disable
and restore user triggers on the fixture tables and truncate them during cleanup.
The harness parks existing bootstrap jobs in an unserved queue and temporarily
stops `ObanFailureEventReporter`, because the exposure-only warehouse has no
generic event tables. It restores the bootstrap queues and original supervised
Oban and reporter processes after the run; persisted Oban errors remain the
failure oracle during measurement.

Smoke pairs 200 hosts and 500,000 active facts in CNPG and StarRocks. Fleet pairs
20,000 hosts and 50 million active facts. Both use all 50,000 synthetic CVEs,
2,551 shared package versions and 51 resolved controls per host. SQL constructs
this already-published starting state, including a completed recovery generation;
fixture preparation and initial full-table checks are excluded from elapsed time.
This does not measure source publication, snapshot rebuilding or mismatch repair
throughput.

Leave `EXPOSURE_RECOVERY_MODE` unset for this benchmark. The timed run uses
the default Oban instance, Basic engine, database peer, default stager and
legacy `maintenance` concurrency of two. Its results do not qualify
[isolated recovery queues](exposure-recovery-queues.md) under load. The fleet job
admits its own per-device jobs. It does not call `perform/1`, drain the queue or
change production queues during the measurement. Deadline or any job error is
an explicit failure. The result is not a pass until every scope has a fresh
matched comparison with 2,500 actionable rows, deployment readiness is true,
and a full warehouse oracle confirms all fact keys and actionable contents.

`EXPOSURE_RECONCILIATION_FIXTURE` reports setup time and assessment storage.
`EXPOSURE_RECONCILIATION_CAPACITY` is intermediate scheduling/comparison evidence.
Only `EXPOSURE_RECONCILIATION_CAPACITY_VERIFIED` establishes the timed result.
Afterward, changing one fact's severity while preserving the row count must
record a mismatch and block readiness; its separately reported negative control
runs outside the capacity timer. Both stores are cleared and checked before the
coordinator removes the disposable databases and verifies absence.

The first paired smoke run exposed a source-query bottleneck. The old scoped
dimension query correlated every catalogue entry with the device's assessments
and deletion watermarks. At only 200 hosts, it remained active just before the
30-second statement deadline, and reconciliation completed no device matches.
The replacement builds the distinct referenced keys once per page, then joins
the dimension catalogue. The full-scope snapshot path continues to page the
catalogue directly. The source view, returned keys, ordering and page size are
unchanged.

### Initial reconciliation measurements (2026-10-28)

The [baseline diagnostic run](https://carverauto.buildbuddy.io/invocation/3cebc714-0ff6-45fe-948e-a78f716443dd)
used source `f0be00f16a9478446fedb57a9d6746b29ecb4d43`, tree
`1eb44cb0ffeeebfd833dcfbc542c641d3da784f9`. It admitted the 200-device workload,
then failed after about 35 seconds with no matched devices. A read-only activity
trace found the scoped dimension query active at 29 seconds before its configured
30-second statement limit. The worker retained the failure as a rollback.

The [fixed smoke run](https://carverauto.buildbuddy.io/invocation/fb518418-5a56-45c0-adc8-8ceb4f629674)
used source `67fe02a045174b03a320ef656daa491ae064f7f1`, tree
`cee2e7f2b93ca2d8b8111b3b8ae418faf2c55470`. All 200 devices matched. Fixture
construction and initial verification took about 31 seconds, excluded from the
timer. Worker completion took about 244 seconds; including full verification,
the run took about 245 seconds. There were no remaining devices or content
violations, and the equal-count severity corruption was rejected. Assessment
storage including indexes was about 0.6 GiB. The canonical connection observer,
teardown and generation release passed, and the external scratch schemas and
grants were independently verified absent.

These are synthetic smoke measurements, not the 20,000-host/50-million-active-fact
fleet result or a p95 guarantee. The full fleet run has not been attempted: the
small-profile throughput remains far below the rate needed for the 15-minute
fleet budget. Task 1.6 remains open. The next capacity work must address that
per-device cost before loading the full source profile; this fix establishes
correct forward progress without claiming that the fleet gate is satisfied.

[Broad hosted BazelCI](https://carverauto.buildbuddy.io/invocation/57fcc5c5-314c-40b4-a238-c6299503c794)
passed all seven child invocations at the fixed source above. Required hosted
PR CI remains a separate final-head gate. No deployment or codec change is
included.

### Reconciliation phase profile (2026-10-28)

A [coarse function trace](https://carverauto.buildbuddy.io/invocation/e23154b5-8875-4696-9bb3-af72faafbb96)
at source `2cd5c24829a4cb082dc19ee90ee1846c96ee09b5`, tree
`5b87bba81a4f99731418fbc89accdb1d2736e083`, retained the same 200-host
workload and two-worker queue. All devices matched in about 255 seconds,
including verification; setup took about 26 seconds separately. The corruption
negative control passed. The temporary tracer measured coarse call/return
intervals without changing the production functions. Tracing overhead and
shared infrastructure make this a diagnostic, not a new latency guarantee.

| Phase | Aggregate inclusive time across workers |
| --- | --- |
| Dimension comparison | About 163 s |
| Current/retained assessment comparison | About 89 s |
| Warehouse fact scan and digest | About 32 s |
| Readiness | About 142 s across 401 calls |

These are summed function durations, not elapsed fleet time. The 401 readiness
calls are two per successful device plus the final deployment-wide check. The
successful worker path now retains the readiness check in `finish_comparison`
and omits its immediate duplicate; deferred and failed work still refreshes
readiness metrics. The comparison, repair, generation and freshness rules are
unchanged.

A separate [eight-worker sensitivity run](https://carverauto.buildbuddy.io/invocation/ab0e0052-5f1f-47c2-8bad-d6ac6f318d9d)
at source `8d940efd8d647be2a8d5d0217af0f00065ae65dc`, tree
`eee316e7017b8efbe4f6c47fa93f805965204b8a`, completed the same 200-host
workload in about 90 seconds, including verification. Setup took about 28
seconds. It used the unchanged production code and temporarily changed only the
benchmark queue concurrency; tracing was disabled. Both diagnostic runs passed
their content and corruption checks, canonical teardown and generation release,
and independent scratch-schema/grant removal checks.

The tracer and diagnostic queue change are absent from the final benchmark.
Production and acceptance concurrency remain two. The eight-worker result does
not establish the two-worker gate or justify a production queue change: even
that small-profile rate is far below the roughly 22 devices per second needed
for 20,000 devices in 15 minutes. The fleet gate remains open.

The [two-worker readiness-only run](https://carverauto.buildbuddy.io/invocation/9347a673-a6c3-4f62-9532-de4e0330d7de)
at source `9271dcda42b11c4f1b4bc0bef74af362346d26c0`, tree
`9921e34786fa4f267c6173263c1d75a54368ddf7`, completed and verified all
200 devices in about 222 seconds, with about 29 seconds of setup excluded.
Content, corruption rejection and cleanup checks passed. This small difference
from the prior untraced measurements is not evidence of a fleet-capacity fix.

A read-only query-plan probe in that run waited until the complete synthetic
assessment set had been analyzed. A preparation check scoped to one device
still scanned all 510,200 assessment rows before joining its device ordinal,
taking about 310 ms. Adding an explicit device-UID lookup to the source predicate
selected the existing index and read only that device's 2,551 rows, taking
about 30 ms in a separate probe. These are individual query observations, not
p95 measurements. The runtime applies this extra predicate to scoped assessment
and deletion-watermark checks; deployment-wide checks retain their original
query. Neither repair changes a codec, page size, concurrency or readiness rule.

The [combined-runtime two-worker run](https://carverauto.buildbuddy.io/invocation/0197fa12-88b5-4a62-bd23-d26afc692d5e)
at source `6785872825e4a6fe8f3b5cff352d82124232191b`, tree
`25a37cb931cf7321d9b91a6d33aa1494989dff35`, included both runtime changes.
All 200 synthetic hosts matched in about 219 seconds of worker time and about
220 seconds including verification; about 33 seconds of setup was excluded.
There were zero remaining devices and zero content violations. The independent
equal-count severity-corruption control was rejected. All thirteen child
invocations passed, including the canonical observer, teardown and generation
release. Scratch schemas and grants were independently verified absent in both
execution contexts.

This single observation is close to the readiness-only result of about 222
seconds and the earlier untraced baseline of about 231-245 seconds. It does not
demonstrate a large end-to-end speedup, a p95 bound or full-fleet capacity. Task
1.6 and the full-fleet gate remain open. Runtime and benchmark files were
verified byte-identical after rebase to `2a09d1b9df3ff574c5e99eb93c6cb0599f9f81cc`;
the measurement remains attributed to the source and tree above.

The [broad hosted validation](https://carverauto.buildbuddy.io/invocation/9f860e8a-4ec7-49ed-8d1a-db98e54ebe33)
on that measured source passed all seven child invocations. Its main suite
reported 453 passed and two skipped; `camera_storage_test` passed on its second
attempt after a `transport_error`, so this was not a retry-free pass.

The subsequent [full hosted live validation](https://carverauto.buildbuddy.io/invocation/c2deec14-3a08-4bf5-884f-0855dbecc979)
at submitted source `2a09d1b9df3ff574c5e99eb93c6cb0599f9f81cc`, tree
`d152f0ee9bf35208b038f7379bea021d50f17a1b`, failed the new preparation-gate
case: the serial shard reported 472 tests and one failure. The fixture's
publication-clearing UPDATE was undone by the publication-preserving trigger,
so it never established the intended missing-publication state. Canonical
observer, teardown and generation release passed, and external schema and grant
absence was independently verified. This run is not a correctness pass. After
repairing fixture setup, the full hosted live lifecycle must pass on the reviewed
source with fresh scratch schemas; final hosted PR CI is also still required.

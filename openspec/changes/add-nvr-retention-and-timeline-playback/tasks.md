# Tasks: NVR continuous recording, retention and unified timeline playback

Stages ship independently in the order of their dependencies, not their
letters. Section references point to [design.md](design.md).

## Dependencies

| Stage | Depends on | Unblocks |
| --- | --- | --- |
| B. Catalog | `add-nvr-operator-settings` Stage A (`NVRArchiveReceipt`, `RecordingArchiveSettings`, `POST /v1/blocks/lookup`, `GET /v1/status`) | R, A.3-A.5, C, D, F |
| R. Reconciliation (no stranded footage) | B; A.4 archive job (R.6 can ship with B.3 and enqueue later); the settings change's inventory page endpoint | C (retention may not ship before R); continuous recording (A) in production |
| A.1 NVR limits and ledger | nothing (the block sizing is already merged in #6660) | A.2 |
| A.2-A.5 Continuous recording and auto archive | A.1, B, R | C, the settings change's Stage B policy and health tabs |
| C1-C8 Local tier, local-only, object retention, holds, alerts | B, R; A.4 for archive-gated eviction; current-history reconciliation for destructive operations on a member | E retention fields, C3a |
| C9 Runtime budget and reserve | nothing for C.13-C.15 (NVR and Core resource in parallel); C.16-C.17 after both | the per-member budget being editable; until then the chart-derived budget is shown read-only |
| C3a Object-tier capacity | B, C.1 (retention credential), C.3 (dispositions), C.2 (hold pins) | F.3-F.4 (hosted reaper) |
| D. Playback | B (works on bounded captures before A ships); D.1 and D.2 can start earlier | D.5 UI |
| E. Settings | the settings change's `/settings/recording` view; each field lands with the stage that uses it | |
| F.1-F.2 (P1) Calculated retention and usage figures | B, C3a usage figure; nothing from control | F.3 |
| F.3-F.6 (P3) Entitlement routes, settings bounds, pending changes, usage report | F.1; control issue: `entitlements` purpose token, push, chart-version gate | F.7 |
| F.7 (P4) Reaper under an entitlement | C3a reaper, F.3; control: plan terms set `reap_oldest` | |
| F.8 Credential delivery (parallel) | C.1; control #182: recordings bucket and keys | SaaS recording at all |
| F.9 Lifecycle | F.3, C.2; control lifecycle workflow | |

Work that can run in parallel from day one, each in a different component:
A.1 (NVR limits and ledger), B.1-B.2 (Core catalog and gap resources), C.1 and
C.2 (retention credential role, hold resource), C.13-C.15 (runtime budget:
Core resource, NVR route, client), D.1 (NVR read listener), D.2 (archive reader
per-request credential mode), R.4-R.5 (NVR inventory state and remote
recovery), F.1 (the shared retention calculator with its test vectors, which
is pure code). R.1-R.2 start as soon as B.1 and B.3 exist; C3a and F.2 start
once B and C.1-C.3 exist; F.3 onward waits for the control issue's token and
gate.

## B. Core catalog of NVR blocks (design B)

- Note (2026-11-21): the dependency table lists operator-settings Stage A `POST /v1/blocks/lookup` and `GET /v1/status` as prerequisites of B, but B.1-B.4 were ticked before those routes existed (operator-settings A2.1 was open). Status, lookup and the ledger page now exist; the other A2.1 routes (archive receipt, archive probe, verify, archive verify) do not. A.3.3 and R.4-R.6 depend on the routes that now exist.

### serviceradar_core
- [x] B.1 `RecordingCatalogEntry` resource, migration and indexes (design B3), admitting sealed and quarantined entries (design B2); create-only registration identity on `(storage_id, block_key)`; database trigger refusing transitions out of `reclaimed` and `deleted`.
- [x] B.2 `RecordingGap` resource and migration (append-only except closing `end_us`).
- [x] B.3 `RecordingBlocks.freeze_and_catalog/6`: freeze plus catalog insert in one transaction under `RecorderOwnership.with_current`; exact retry returns the entry; conflicting descriptor refused.
- [x] B.4 `RecordingBlocks.acquire_upload/4` refuses blocks stored on an NVR `LocalStorageBinding`.

### serviceradar_nvr and serviceradar_nvr_client
- [x] B.5 `GET /v1/blocks/<id>/descriptor` returning canonical descriptor bytes from the existing read pool; client function.

### serviceradar_core_elx
- [x] B.6 `NVRWorker` registers its block through B.3 before releasing its claim; a block it cannot register is left to the reconciler (R).
- [x] B.7 Time basis observation: inbox stamps admission UTC per access unit; worker records first-unit PTS and receipt time (design T).

### web-ng
- [x] B.8 Settings `cameras` tab block list reads catalog state (copy states, time basis) alongside the settings change's lookup join.

### Verification
- [x] B.9 Tests through the real freeze path: exact retry, conflicting descriptor, block with no Core authority cataloged only as a quarantined entry (never frozen or played), terminal-state trigger refuses revival. Follow the test-audit skill; tests delete the rows they create.

## R. Reconciliation: no stranded footage (design R)

### serviceradar_core
- Note (2026-11-21, flagged for the owner): the recording plane (design section 4) holds that an elapsed lease alone is not proof of physical retirement. For an INCOMPLETE journal this change keeps that stricter reading: a lapsed claim is not enough; the Core worker must have exited and the NVR must report no active session for the source and profile (design R3 "Writer retired"). `freeze_historical/3` as merged accepts a released, superseded or lease-expired claim; before R.6 adopts incomplete journals it must also require those two facts. Sealed blocks are unaffected (a sealed journal is immutable).
- [x] R.1 `RecordingBlocks.freeze_historical/3` (system actor, reconciler only): every live-freeze check except claim liveness, replaced by writer retirement; same row lock as the live freeze; catalog insert in the same transaction (design R3).
- [x] R.2 Rotated-block adoption: create the missing `RecordingBlock` row from the reserved predecessor when the capture identity is unallocated, advance the claim's `next_block_sequence` when it is the same epoch, then R.1 (design R3).
- [x] R.3 Reservation resolution state on `RecordingBlock` (or a side table) so a reservation resolved as adopted, `block_absent` or quarantined is not re-examined; quarantined catalog entries carry the evidence for unattributable and unrecoverable blocks (design B2, R2).

### serviceradar_nvr and serviceradar_nvr_client
- Note (2026-11-21): the inventory page (`GET /v1/blocks?after=&limit=`), lookup and status routes and their client functions now exist, reporting `sealed`, `incomplete`, `unresolved` and `absent` and the descriptor digest for sealed blocks from the journal. `tombstoned` waits for the C.6 disposition journal, so R.4 stays open.
- [ ] R.4 Inventory page reports block state (`sealed`, `incomplete`, `tombstoned`) and descriptor digest for sealed blocks (extends the settings change's `GET /v1/blocks` page); client function.
- [x] R.5 `recover_block/2` over the private listener (`POST /v1/blocks/<block_id>/recover`), refusing only when an active session or publication touches that block; a verified journal with no committed fragment is removed (design R4 step 5); client function.

### serviceradar_core_elx
- Note (2026-12-12): `NVRReconcileJob` runs every 5 minutes from Core's unresolved reservations: it adopts sealed blocks, recovers incomplete ones, resolves absent ones and marks unrecoverable journals. R.6 stays open for paging the inventory (rotated and unattributable blocks, steps 4 and 6), the archive state machine on every pass (step 1), the run after each uncertain capture and the `incomplete_tail` gap.
- [ ] R.6 `NVRReconcileJob` per member (every 5 minutes and after each uncertain capture): page inventory, classify each block (design R4 steps 1-6), adopt, recover, record gaps, apply the archive state machine (design A6) at registration and on every pass.
- [ ] R.7 Quarantine (design R2): NVR `.quarantine/` partition on the same volume, accepted by inventory and counted by the ledger in bytes and against the block cap; move an unrecoverable or unattributable block or journal there; quarantined catalog entry (`local_state = quarantined`, reason, receipt; `recording_block_id` NULL when never frozen); archive state per the archive state machine (design A6), with the NVR quarantine archive route copying its partition files and manifest to `_quarantine/`; gap per the quarantined-gap rule (design R2); excluded from playback, eviction, object retention and the reaper; removed only by an audited `operator_quarantine` disposition of the catalog entry (NVR reclaim against the receipt digests plus deletion of any `_quarantine/` objects). The alarm clears only when the entry is removed. Quarantine in place of a sealed, not yet verified entry per design R4 step 1, keeping its frozen descriptor and `archive_binding_id`.
- [ ] R.7a Binding rule (design R8, B3): `archive_binding_id` and `quarantine_binding_id` assigned and kept per transitions 1 to 3 of the archive state machine (design A6), including its one exception, the quarantine re-target of an unverified quarantine copy; reason classes `binding_without_history` and `binding_compromised` (design B3).
- [ ] R.7c Request an amendment of add-edge-production-time-admission Decision 10 and its camera-recording requirement so they agree with design PD8: a block whose camera policy is `local_only`, or that became `not_required` when archiving was turned off, ends at its local catalog entry or local quarantine receipt even while a destination is configured.
- [ ] R.7b File follow-ups against add-edge-recording-archive for the three older-path stranding paths in design R8 (unknown dispatch outcome left `:reconciliation_required`, permanent `:archive_binding_conflict`, leftover storage-service scratch halting uploads); this change implements none of them.
- [ ] R.8 Alarms through `TripwireHealth.record/4` (design R5, C8): the archive state machine's alarms (design A6 table Alarm column, including `archive_missing` and `archive_delete_blocked`), any quarantined block, block unreconciled past its bound, reconciliation paused over 1 hour.
- [ ] R.9 Backlog figures (unarchived count, bytes, oldest unarchived age, unreconciled count, quarantined blocks and bytes) published through the settings change's JetStream backlog telemetry.

### web-ng
- [x] R.10 Settings `health` tab: the R.9 figures and alarms per member; quarantine list with operator actions (audited disposition, export), gated by `settings.recording.operate`.

### Verification
- [ ] R.11 Synthetic cases through the real NVR and Core paths: uncertain capture later reconciled; rotated second block adopted; mismatched identity or clock epoch is quarantined, never adopted; concurrent live and historical freeze yield one entry; archive outage then catch-up with no reclaim before verification; incomplete journal recovered with an `incomplete_tail` gap; unrecoverable journal is quarantined and stays until an operator disposes of it, where a quarantined gap is recorded only when that block's camera and its own media interval are known; otherwise the entry appears only on the health tab's quarantine list (design R2); each block ends in exactly one terminal outcome of design R2; an archive binding change does not stop pending blocks archiving to their registered binding; a recorded binding lost from retained history quarantines a pending entry and leaves a verified entry untouched, and a lost quarantine binding re-targets only an unverified quarantine copy (design A6 transition 3); reconciliation pauses while history is unresolved.

## A. Continuous recording that fits the volume (design A)

### A.1 serviceradar_nvr and serviceradar_recording (parallel with B)
- [x] A.1.1 Block sizing baseline, merged in #6660: `SERVICERADAR_NVR_MAX_BLOCK_FRAGMENTS` (default 150, range 8 to 256), 16 MiB block limit and 2 s minimum fragment unchanged, Core capture ceilings 270 s / 8,100 frames / 12 MiB, chart NVR session limit 300 s. This removed the two-block capture hazard (design 1.2); Stage A builds on it without changing it.
- [x] A.1.2 Incremental inventory ledger in `Capacity` with paged boot rebuild (`:nvr_inventory_rebuilding`), bounded rotating audit (`:nvr_inventory_mismatch` closes admission) and `SERVICERADAR_NVR_MAX_BLOCKS` (default 131,072, ceiling 262,144).
- [ ] A.1.3 Release tests: full-cap refusal leaves reads, archive and receipts working; ledger rebuild after restart; audit mismatch closes admission without touching files; a request never rotates inside the coordinator's bounds.
  - Note (2026-11-21): covered so far: at the cap, descriptor reads and lookups keep working; restart rebuilds the same charge; an unrecorded directory closes admission with no file changed; a volume larger than one rebuild page reports `rebuilding` first. Still open: archive and receipt writes at the cap (archive suite), and the "never rotates inside the coordinator's bounds" case.

### A.2 serviceradar_core
- [x] A.2.1 `CameraRecordingPolicy` fields from design E1 (resource named by the settings change), PaperTrail audited; policy edits are assignment transitions.

### A.3 serviceradar_core_elx
- Note (2026-11-21, owner decision via coordinator): phase 1 builds the continuous recorder in core-elx, strictly behind the `ServiceRadarRecording.Inbox` and the NVR ingest contract; recording-plane task 2.3 later replaces only its media source. The NVR path is the only continuous recording path; the core-local spool (`add-persistent-camera-spool`, VMS 1.x) stays bounded capture and gets no continuous mode.
- Note (2026-11-22, owner decision): `SERVICERADAR_CAMERA_RECORDING_ENABLED` (rendered from the Helm chart value `nvr.ingest.client.cameraRecordingEnabled`) is the single canonical switch enabling continuous recording for cameras with a `CameraRecordingPolicy` where `mode == :continuous`. When enabled, `ContinuousManager` reconciles all `mode == :continuous` policies; cameras without a `:continuous` policy remain unaffected.
- [x] A.3.1 `ContinuousRecorder` under the recording supervisor: relay open with recorder consumer lease, one claim per run, one inbox per run, block loop with soft and hard bounds (design A2, A3).
- [x] A.3.2 Keyframe-aligned handover with bounded inbox; exact gap accounting by relay sequence and PTS; gap rows with reasons (design A4, A7).
- [x] A.3.3 Uncertain outcome handling by lookup under the live claim (design A3 table).
- [x] A.3.4 Continuous path uses the A.1.1 ceilings as hard bounds with soft targets 260 s / 7,800 frames / 10 MiB for keyframe cuts (design A4).
- [x] A.3.5 Drift check and re-anchoring (design T).

### A.4 serviceradar_core_elx archive scheduler
- [ ] A.4.1 `ArchiveBlockJob` (Oban, unique per entry, queue `nvr_archive`): state guard, receipt recording and catalog transition in one transaction, busy snooze, backoff, terminal classes (design A6); a re-archive request (design A6 transition 8) never takes a retained receipt as success: it checks the local bytes, HEAD absence and the recorded binding, PUTs, and records `verified` only on a read-back match; a refused request returns the entry to `missing`, while provider errors, unknown outcomes and `archive_busy` retry or snooze and 409 `archive_receipt_conflict` or 422 are `failed_terminal`, as in the job steps. (First-time upload, atomic receipt recording + `:verified` transition, busy/held snooze, indefinite retryable snooze backoff, narrow terminal classes, Transition 8 identical-receipt refusal, and best-effort `NVRWorker` enqueue are implemented; full Transition 8 re-archive supersession with local byte check, HEAD absence, retained-binding check, and NVR re-archive PUT remains deferred.)
- [ ] A.4.2 Backlog numbers from catalog and jobs for the settings change's backlog telemetry (JetStream, EventWriter).

### A.5 helm and docs
- Note (2026-11-21): `SERVICERADAR_NVR_MAX_SESSIONS` has a hard ceiling of 16 in `ServiceRadarNVR.Config`, which caps a member at 16 continuously recorded cameras. Sizing sessions to assigned cameras (below) and the multi-thousand-camera target need that ceiling raised or more members; this needs a decision before A.5.1.
- [ ] A.5.1 Chart: NVR session count sized to the member's assigned cameras; `SERVICERADAR_NVR_MAX_BLOCKS` value; archive memory guidance unchanged (one slot, 16 MiB block, 48 MiB locked).
- [ ] A.5.2 Docs: `docs/nvr-ingest.md` and `docs/nvr-runtime.md` updated for block bounds, continuous runs, ledger and cap behavior.

### A.7 Later: larger blocks and very large volumes (design A5, A8)
- [ ] A.7.1 BLOCKED on Longshore multipart (task 2.2) and its provider qualification (recording-plane 3.4): multipart archive of `media.m4s` in parts of at most 16 MiB, then raise the NVR block byte limit and Core byte ceiling so blocks close on time (about 300 s) at any bitrate.
- [ ] A.7.3 LATER (A5b): sharded block directory layout for newly installed volumes, recorded in bootstrap evidence; aggregate per-shard ledger with per-block entries only for blocks with missing publication allowances; streamed boot rebuild; block cap default derived from the budget (budget / 4 MiB, 4,096 to 16,777,216). Needed before one volume keeps more than about 262,144 blocks.
- [ ] A.7.2 Archive slot count beyond one per member (the library maximum is two live clients per VM, including draining ones), after throughput measurement.

### Verification
- [ ] A.6 Synthetic continuous run across several blocks: contiguous handovers, forced overflow produces an exact gap, NVR refusal produces a gap, archive retries until verified. Real camera acceptance only after synthetic success and explicit approval. (Synthetic unit tests for multi-block contiguous handovers, soft/hard bounds, forced handover overflow gap, NVR refusal gap, uncertain lookup resolution, drift re-anchoring, policy/control stop, and `ArchiveBlockJob` enqueue are passing in `continuous_recorder_test.exs`; real camera acceptance remains gated on explicit approval.)

## C. Retention and reclaim (design C)

### serviceradar_core (C.1-C.2 parallel with B)
- [x] C.1 `ArchiveCredentialResolver` role `:retention` (DELETE, HEAD); `retention_credential_secret_id` on `RecordingArchiveSettings` with credential-usage loader, destroy guard and validation.
- [x] C.2 `RecordingHold` resource and migration, permission `devices.cameras.recordings.hold`, acceptance serialized with deletion intents on covered entries; pinned-copy rule (archive copy when verified, else local; pin moves on verification and back whenever the held entry's archive copy is `missing`, however found, design C4); daily bounded HEAD re-check of held archive copies as one discovery path.
- [x] C.3 `RecordingDisposition` append-only resource and migration.
- [x] C.4 Retention fields on `RecordingArchiveSettings` per design E1: watermarks; mode-plus-value pairs for maximum local age, window alert, local-only target, local-only maximum age and archive retention, each with a check constraint that the value is present and in bounds exactly when the mode needs it; `local_only_full_policy` with confirming actor and time; the per-policy archive retention override; a warning, not a refusal, when a limited archive retention is shorter than a limited maximum local age; `archive_deleted_reason` on the catalog entry (design B3).
- [ ] C.5 Receipt version 2 with per-object version ID; v1 still accepted.

### serviceradar_nvr and serviceradar_nvr_client
- [ ] C.6 `POST /v1/blocks/<id>/reclaim` bound to an operation ID and the expected descriptor SHA-256, or for a quarantined catalog entry the receipt's per-file SHA-256 (design R2, R6): fsynced tombstone in a disposition journal, then unlink; boot completes tombstoned removals; lookup reports `reclaimed`; inventory and ledger accept the journal entry.

### serviceradar_core_elx
- [x] C.7 Local retention job per member, every 60 s from `GET /v1/status`: the C1 eviction table, row (q) quarantined entries first (never selected, pinned by `quarantined_bytes`), then by archive state: space eviction from high to low water over kind (a) and, under `overwrite_oldest`, kind (b) in one oldest-first order; age eviction of kind (a) by `max_local_age` and of kind (b) by `local_only_max_age` whatever the full policy; kind (c) never; only cataloged, reconciled blocks whose local copy is not a hold's pinned copy; hold check and disposition intent in one transaction; NVR reclaim; lookup re-check; at most 500 blocks per pass.
- [ ] C.8 `ArchiveRetentionJob`: HEAD match, versioned delete, HEAD 404 re-check, object-changed and provider-lock handling (design C3; `blocked_by_provider` per design A6 transition 7); each pass resumes entries left in `deleting`; deletes only the archive copy and records a present local copy as local only after archive expiry; never selects a quarantined entry's `_quarantine/` copy. Uses `ServiceRadar.HTTP.EgressClient` and the existing signer.
- [ ] C.9 Per-kind rates (15-minute and 6-hour byte sums divided by their window lengths), pinned bytes per C1a, the common-cutoff solve for the per-kind window (C1a, as in C3a), and time-to-full from pinned growth (C5), per member from catalog and status; what-if projection function used by the policy tab.
- [ ] C.9a Storage health checks through `TripwireHealth.record/4`, raised and cleared each pass (design C8).
- [ ] C.10 Daily retention audit sample (design C6).

### helm and docs
- [ ] C.11 Provider egress NetworkPolicy for core-elx (install value); docs: retention credential, why provider lifecycle is limited to incomplete uploads and probe residue.
- [ ] C.11a Chart: derive `nvr.reserveBytes` (max(64 MiB, 1% of `nvr.storage.size`)) and `nvr.maxSpoolBytes` (85% of the size minus the reserve) when unset, using `serviceradar.quantityBytes`; refuse an explicit budget plus reserve larger than the volume; helm unittest cases for 20 GiB and 100 GiB.

### serviceradar_nvr (budget ceiling)
- [ ] C.11b Raise the `SERVICERADAR_NVR_MAX_SPOOL_BYTES` ceiling from 1 TiB to 1 PiB (`config.ex:22`; decided, design C1); report effective budget in `GET /v1/status`.

### C9. Runtime budget and reserve (design C9)
- [x] C.13 serviceradar_core: `NVRStorageSettings` resource and migration keyed by storage UUID (budget and reserve mode-plus-value, monotonic revision, PaperTrail); save-time bounds against install values, volume capacity and pinned bytes from the catalog (design C1a).
- [ ] C.14 serviceradar_nvr: `PUT /v1/storage/settings` on the pinned listener (canonical JSON at most 1 KiB, storage UUID and recovery generation check, revision ordering, bounds against install values and a fresh volume measurement); persist `.storage-settings.json` beside `.storage-id` (temp, fsync, rename, directory fsync) charged to the control reserve; inventory accepts the root entry; `Capacity` applies it atomically; boot loads or refuses it; `GET /v1/status` reports applied values, revision, install ceiling and floor, volume capacity and settings state.
- [ ] C.15 serviceradar_nvr_client: settings push function.
- [ ] C.16 serviceradar_core_elx: `NVRStorageSettingsSyncJob` pushing desired revisions, retrying, recording refusals; health check for pending over 10 minutes or refused.
- [x] C.17 web-ng: `recorders` tab per-member budget and reserve with desired versus applied; read-only install values until C.13-C.16 land.
- [ ] C.18 Tests: revision ordering and idempotent retry; bounds refusals; lowering below usage stops admission without deleting; budget below pinned bytes refused by Core; persisted setting survives restart; lowered install ceiling refuses a persisted budget at boot.

### Object-tier capacity (design C3a)
- [x] C.19 serviceradar_core: object budget, watermarks and `object_capacity_policy` (with confirming actor and time, or the entitlement revision; the recorded `reap_oldest` selection states that it also authorizes later local eviction of blocks whose archive copy was reaped) on `RecordingArchiveSettings`; catalog-derived object usage summed over every retained binding in the active binding's bucket, including uploads in flight, with other buckets reported separately (design C3a); non-reapable bytes and usage as defined once in design C3a (including quarantine objects, each object counted once: a quarantine object only in the quarantine term, with or without a receipt, in flight or not).
- [ ] C.20 serviceradar_core_elx: object reaper in the retention job (archive copies only, oldest unheld blocks first, never a quarantined entry's `_quarantine/` copy; a remaining local copy is kept and the entry recorded as local only after archive reaping, never re-archived; audited dispositions with reason `object_capacity` recording whether the local copy remained; at most 500 blocks per pass, usage re-read each pass); `stop_archiving` holding archive jobs (design A6 "Held jobs"); non-reapable-bytes stop; gap reason `archive_capacity_exhausted` when the local tier then fills.
- [ ] C.21 serviceradar_core_elx: health checks `storage.recordings.object_capacity_binds`, `object_days_to_capacity` (the design C3a `days_to_capacity` equation, branched on budget mode and recorded policy), `object_used_percent`, `object_overage_active`, `object_held_exceeds`, `object_archive_paused_capacity`, plus `archive_missing`, `held_archive_missing` and `archive_delete_blocked` (design C8); one OCSF event per reaper pass that deletes, through `OcsfEventPublisher.publish/2` (family `:camera`). The retention cutoff calculation is F.1; `days_to_capacity` is C3a.
- [x] C.22 web-ng: `retention` tab object budget, watermarks and policy with the "can delete the last copy, including by later local eviction of blocks whose archive copy was reaped" statement before confirmation; effective object retention beside configured retention; how much footage exists only on local storage and from when; read-only when a storage entitlement is applied (F.5).

### Verification
- [ ] C.12 Tests: reaper keeps usage within budget by deleting archive copies only; bucket full with a large local volume keeps local history local only after archive reaping, never re-archived; a reaped block is later evicted locally under the local budget; a held block is neither reaped nor loses its pinned copy; `stop_archiving` pauses archiving without deleting and recording continues locally; held archive bytes alone stop archiving with a critical alert; held blocks' local copies evictable once archived and pinned before; a hold covering an entry in `missing`, whether found by the re-check or before the hold was placed, raises `held_archive_missing` and moves the pin back; budget eviction from high to low water with archiving on; unlimited maximum local age evicts local copies only by budget while object retention deletes expired archive copies and keeps the local copies, local only after archive expiry; local-only with no destination records, plays, holds and retains with no archive work; maximum-age eviction; kind (c), unreconciled and pinned held copies never evicted; archive outage fills the volume, admission stops with a gap and alerts, then recovers; local-only ring buffer skips held blocks; local-only stop when full and unset policy behave the same; a mixed member evicts a local-only camera's oldest block under `overwrite_oldest` in one oldest-first order; a mixed member with `stop_when_full` counts local-only footage as pinned and reports it; a kind (c) copy (design C1), including `awaiting_binding`, is never selected, including by `overwrite_oldest`; a `not_required` block on a mixed member is not aged by `max_local_age` and is aged by `local_only_max_age` under each full policy; the per-kind window and pinned-growth time-to-full match the design C1a worked examples (24 h and about 54 days with 20 GB pinned; 0 and about 5.7 days with 82.8 GB pinned); `missing` and `deleting` local copies are pinned and never evicted, and `missing` raises `archive_missing` with or without a hold; a delete refused by a provider lock returns the entry to `verified`, counts its bytes as non-reapable, is skipped by the reaper, keeps its local copy kind (a) and raises `archive_delete_blocked` after 24 h (design A6 transition 7); a `deleting` entry left by a crash is finished by the next retention pass; holds inside P1 or P3 are counted once (design C1a holds table); time-to-full reports not filling when an age ceiling caps pinned growth (design C5 examples); the admission-stop alert names the pinned cause; turning archiving off moves pending and `failed_terminal` entries to `not_required`, keeping their recorded binding, cancelling jobs and clearing the failed-entry alarm (design A6 transition 5); uploads continue between object low and high water when T is 0; held footage filling the budget stops recording; alerts deduplicate and clear; hold before and after deletion intent; terminal states not revived by archive jobs, receipt import or registration; NVR crash mid-reclaim; versioned delete never uses a bare delete marker; object retention unenforced without a retention credential.

## D. Unified timeline playback (design D)

### serviceradar_nvr and serviceradar_nvr_client (parallel)
- [x] D.1 Read listener: `GET /v1/blocks/<id>/init` and `/fragments/<n>` with expected descriptor digest; separate mTLS pin and read token; separate playback read pool (default 8); chart NetworkPolicy from web-ng to the read port.

### serviceradar_core_elx (parallel)
- [x] D.2 Isolated archive reader per-request credential mode for CNPG-credentialed bindings (operator-created or Cloud-delivered): per-request destination, reader credential and exact plan; key-family check; admission install bound (default 8).

### web-ng
- [x] D.3 Timeline API: coverage, playlist across blocks (design D2), init and fragment with copy resolution and digest check (design D3), `source` forcing, `X-Recording-Copy`, bounds (design D4); quarantined catalog entries never served; a `quarantined` gap only when that block's camera and its own media interval are known, otherwise the entry is only on the health tab's quarantine list (design R2).
- [x] D.4 Authorization on every request and `RecordingAccessAudit` per playlist window (design D7); resource and migration in serviceradar_core.
- [x] D.5 Timeline mode on `/cameras/:camera_source_id/recordings`: coverage bar with copy states (including local only after archive expiry or reaping), gaps, not scheduled and deleted regions; time basis labels; automatic adjacent-window loading; served-copy indicator; holds. No database queries in disconnected mount.

### Verification
- [ ] D.6 Synthetic footage played across a local-to-archive boundary, after local reclaim, after NVR loss, with forced sources, across a gap and across an epoch change; an independent decoder checks frames. Browser qualification of discontinuities and gap handling with the pinned hls.js.

### Later (not in this change's acceptance)
- [ ] D.7 Multi-camera synchronized scrubbing.
- [ ] D.8 `camera_reported` time basis from validated RTCP mappings.
- [ ] D.9 Shared fragment cache.

## E. Settings and UI surface (design E)

- [x] E.1 `policy` tab: per-camera policy table with bytes-per-day estimates per profile and the what-if panel before saving (projected window, provider throughput needed against measured provider throughput, blocks per day against the cap, sessions against the limit).
- [x] E.2 New `retention` tab (added to the view's `supported_tabs/0`): watermarks, maximum local age with "no limit", alert threshold, local-only full policy with explicit confirmation, local-only target and maximum age with "keep until the volume is full", archive retention with "no limit"; preview of what a change would evict before saving; fully usable with archiving off. `archive` tab: retention credential slot, and "Local only: no object storage configured" as a normal state. Enabling archive requires an active binding; ending the only active binding while archive is enabled warns that footage registered while no destination is active, and quarantine copies not yet assigned one, will wait in `awaiting_binding`, while footage that recorded a binding ending in retained history for a reason that is not compromise-class keeps archiving under it (design PD10, A6, E1).
- [x] E.3 `health` tab: `missing` entries with audited re-archive and accept-the-loss actions (design A6 transitions 8 and 9; re-archive offered only when `local_state` is `present` or `quarantined` and refused, leaving the entry `missing`, unless transition 8's conditions hold; accept-the-loss changes `archive_state` only, so a quarantined entry stays row (q); accept-the-loss on a held entry requires the hold's release authority; disposition reason `archive_loss_accepted`); per member "local storage holds about N hours/minutes at the current rate" with its binding bound, used and pinned bytes against watermarks, time-to-full, current storage alerts, retention status, gaps by reason, ledger state.
- [x] E.4 Update `add-nvr-operator-settings` in whichever change lands second: its hot-window requirement becomes a maximum local age (ceiling) with capacity eviction, and its D13 local-only wording becomes the explicit full policy (design E2).

## F. SaaS storage entitlements (design F)

Control-plane work (pool, allocations, floors, portal split, 24 h pending
decrease, provider sampling, metering, billing, notices) is in the control
storage-entitlements issue and #182, referenced, not repeated here.

### P1: calculated retention and usage figures (no control dependency)
- [x] F.1 Shared calculator (serviceradar_core, pure functions): per-policy rates (24 h and 7-day mean, nominal estimate with the 1.02 overhead), the common cutoff T solved piecewise, effective retention and binding bound per policy; unit tests for vectors V1-V6 (design F5), published so control copies them.
- [x] F.2 web-ng: retention tab shows archive size, held bytes, rates and "holds about N days" per policy with configured versus effective and the binding bound; what-if before saving; self-hosted operator budget with alerts only while the reaper flag is off.

### P3: entitlement contract and delivery (depends on control issue)
- [x] F.3 serviceradar_core: `StorageEntitlement` singleton resource and migration (revision, canonical SHA-256, applied time, per-consumer fields, pending block), PaperTrail audited.
- [x] F.4 web-ng: `entitlements` purpose in the control-plane runtime auth plug (token, `X-ServiceRadar-Deployment-Ref`, `X-ServiceRadar-Entitlement-Generation`); `PUT` and `GET /v1/storage/entitlement` with schema validation, revision ordering, idempotent replay and refusal of unknown fields; hosted install holds archive admission until applied.
- [x] F.5 serviceradar_core and web-ng: settings bounds from the entitlement (read-only object budget and policy, retention bounded by `max_days` with "limited by your plan", configured versus effective, camera limit on policies); pending change display and application at `effective_at`.
- [x] F.6 web-ng and serviceradar_core: `GET /v1/storage/usage?from=` (closed UTC days, bounded pages, report revisions, opaque policy references) and current-day gauges on `/metrics`.

### P4: reaper under an entitlement (depends on control plan terms)
- [x] F.7 Enable the C3a reaper for `reap_oldest` from the entitlement (archive copies only; remaining local copies stay, local only after archive reaping, under the C1 eviction table); capacity policy recorded with the entitlement revision.

### Parallel: credentials (depends on control #182)
- [x] F.8 web-ng and serviceradar_core: `PUT /v1/media/archive-credentials/:role` (writer, reader, retention) writing `network_credential_secrets` rows marked `managed_by = control_plane` with a generation, pointing the settings slots; GET with generation and status only; read-only rows and "Managed by ServiceRadar Cloud" in the credential-usage inventory; rotation with destination test and drain of the previous generation.

### Later: lifecycle (depends on control lifecycle workflow)
- [x] F.9 Suspension through the existing durable recording stop with archive jobs held (design A6 "Held jobs") and retention and reaping continuing; `GET /v1/storage/holds?cursor=` held-object manifest for termination; holds never deleted by deprovisioning.

### Cross-change
- [ ] F.10 Request an amendment in `add-vms-storage-playback-engine`: its `cloud-control-plane.md` custody text and the `mediaStorage.providerSecretName` path either migrate to the credential broker or are recorded as the one infrastructure exception; this change keeps every NVR archive credential in the CNPG inventory (design F7).
- [x] F.11 Tests: revision ordering, replay and refusal; hosted hold before the first entitlement; self-hosted unaffected; bounds and pending application; usage report replay; managed credentials read-only; rotation drain; suspension keeps holds and retention.

Out of scope: the StarRocks warehouse consumer, a separate product follow-up under the same allocation contract.

## Validation

- [x] V.1 `openspec validate add-nvr-retention-and-timeline-playback --strict`.
- [ ] V.2 Each stage runs remote builds and tests and goes through the no-mistakes gate; fixtures are synthetic.

---
title: Camera Recording & NVR
---

# Camera Recording & NVR

ServiceRadar records camera video streams through `serviceradar-nvr` StatefulSet
members orchestrated by `core-elx`, tracks sealed blocks and retention state in
CNPG, optionally archives sealed blocks to S3-compatible object storage, and
serves unified wall-clock playback and evidence holds from the Web UI.

Operator configuration lives under **Settings -> System -> Camera Recording ->
Recording & Storage** (`/settings/recording`), while historical playback and
evidence holds live on each camera's **Recordings** page
(`/cameras/:camera_source_id/recordings`).

## Architecture and prerequisites

Camera recording separates deployment-owned workload topology from
operator-managed runtime settings:

| Layer | Component | Responsibility |
| --- | --- | --- |
| **Media spool & object I/O** | `serviceradar-nvr` StatefulSet | Owns one replicated PVC and one immutable storage-lifetime UUID (`storage_id`, for example `00000000-0000-4000-8000-000000000011`) per ordinal (`serviceradar-nvr-0`, `serviceradar-nvr-1`). Seals fragmented MP4 (`init.mp4`, `media.m4s`, `descriptor.json`) blocks on disk and uploads or verifies archive objects directly against S3-compatible storage. |
| **Relay & orchestration** | `core-elx` | Hosts the shared camera relay pipeline, acquires recorder ownership fences in CNPG, supervises capture and archive operations, and queries NVR member endpoints over pinned mTLS and bearer tokens. |
| **Control plane & catalog** | CNPG (`serviceradar_core`) | Stores block reservations (`RecordingBlock`), sealed and quarantined catalog entries (`RecordingCatalogEntry`), verified archive receipts (`NVRArchiveReceipt`), gaps (`RecordingGap`), holds (`RecordingHold`), append-only deletion/loss dispositions (`RecordingDisposition`), access audits (`RecordingAccessAudit`), and runtime settings. |
| **Operator UI & playback API** | `web-ng` | Renders `/settings/recording` and `/cameras/:camera_source_id/recordings`, enforces RBAC and camera scope on every request, assembles multi-block HLS v7 VOD playlists, and enforces bounded in-flight read admission. |

The AXIS, ONVIF, generic RTSP and UniFi Protect plugins ignore valid RTP
duplicates even across sequence number wraparound. They discard
the entire H.264 picture when they detect packet loss, broken fragments, a
forbidden bit set in a NAL header, or a truncated STAP-A aggregate.

After the first picture, the plugin skips one media sequence number when
video resumes. This signals a gap to the recorder regardless of how many
packets were lost or discarded.

### Deployment prerequisites

1. **Enable the NVR workload in Helm (`nvr.enabled: true`) on replicated storage.**
   NVR does not implement application-level media replication; each StatefulSet
   ordinal relies on a qualified replicated CSI storage class (such as Longhorn
   or Ceph RBD) with a retaining PVC lifecycle so local spools and unarchived
   backlogs survive single-node loss.
2. **Verify `core-elx` reachability and NVR client configuration.** `web-ng`
   queries `core-elx` over bounded ERTS RPC to inspect
   `CameraRecording.Supervisor` status and mounted NVR member identities. When
   `core-elx` is unreachable or NVR is not installed, `/settings/recording`
   reports explicit `unknown` or `NVR is not installed` banners rather than
   rendering empty lists.
3. **Satisfy the Deployment Recovery Gate.** Every recording, reconciliation, and
   destructive retention path checks the read-only deployment recovery gate
   (`:nvr_recovery_gate` on Core and the per-member gate on each NVR pod). See
   [NVR runtime and replicated storage: Deployment recovery gate](https://github.com/carverauto/serviceradar/blob/staging/docs/nvr-runtime.md#deployment-recovery-gate)
   for the bootstrap and post-restore gate procedure.

:::important Read-only recovery gate boundary
The Settings UI and HTTP API **report** Core and per-member recovery gate states
(`ready`, `closed`, `not_configured`, or `unknown` with the active generation
prefix), and **never** open, close, or modify the gate. Gate authority stays in
deployment control outside CNPG backups and GitOps rollbacks so a database
restore cannot silently re-open recording or retention against unverified media
volumes.
:::

### Install topology vs CNPG runtime settings

No runtime recording or retention choice uses a Helm value. Install topology
stays in Helm/deployment configuration (`nvr.enabled`, `nvr.replicas`, storage
UUIDs, workload mTLS, `nvr.archive.providerEgress` network policies, and
install capacity bounds `nvr.maxSpoolBytes` / `nvr.reserveBytes`). Operational
choices -- archive destinations, selected `s3_compatible` credentials,
per-camera recording policies, local and object retention rules, and per-member
desired byte budgets -- persist in CNPG with deterministic code defaults when no
row has been saved yet.

---

## Recording & Storage settings (`/settings/recording`)

Open **Settings -> System -> Camera Recording -> Recording & Storage**
(`/settings/recording`), or search the Settings command palette (`Ctrl+K` /
`Cmd+K`) for `camera`, `nvr`, `vms`, `recording`, `archive`, `s3`, `bucket`,
`storage`, `cost`, `retention`, or `playback`. Opening the view requires at least one of
`settings.recording.view`, `settings.recording.manage`, or
`settings.recording.operate`.

The top banner displays four live status indicators: **NVR client installation**,
**Core recovery gate**, **`core-elx` reachability**, and **Capture supervisor**,
along with a **Refresh status** action. Below the banner, tabs organize
day-to-day operations.

### 1. Recorders (`?tab=recorders`)

The **Recorders** tab shows NVR runtime readiness, active storage mode (`Local +
archive` or `Local only: no object storage configured`), and per-member local
byte budgets (`NVRStorageSettings`, `platform.camera_nvr_storage_settings`).

- **Honest unknown states.** If `core-elx` or an NVR member's `GET /v1/status`
  endpoint does not respond within the RPC deadline, member readiness, recovery
  gate state, and live disk measurements render as **`unknown`**, never as an
  empty or absent recorder list.
- **Recorder storage not yet qualified.** Shown while any listed recorder
  storage has no `LocalStorageBinding` registration. It describes the disk, not
  the footage: recordings on it play normally.
- **Install defaults from PVC capacity.** By default (`install_default`), Helm
  derives each member's reserve floor as `max(64 MiB, 1% of PVC)`
  (`nvr.reserveBytes`) and its local spool ceiling/default as
  `floor(85% of PVC) - reserve` (`nvr.maxSpoolBytes`). On a `100 GiB` PVC, that
  yields a `1 GiB` reserve and an `84.0 GiB` spool budget, leaving 15% headroom
  for filesystem metadata, journals, and publication records.
- **Per-member desired budget and reserve (`NVRStorageSettings`).** Keyed by the
  member's storage UUID (`storage_id`, for example
  `00000000-0000-4000-8000-000000000011`), administrators with
  `settings.recording.manage` can set `budget_mode` and `reserve_mode` to
  `install_default` or `custom` (`AshPaperTrail`-audited, with monotonic
  `revision`):
  - **Custom budget bounds:** must be at least
    `pinned_bytes + 33,554,432` (`pinned_bytes + 32 MiB`, reserving two `16 MiB`
    block reservations above the member's non-evictable `P1..P5` bytes) and at
    most `1 PiB`, the install ceiling (`nvr.maxSpoolBytes`), and
    `volume_capacity_bytes - effective_reserve_bytes`. Lowering a budget below
    current disk usage (while staying at or above the pinned floor) is permitted:
    it pauses new capture admission until retention eviction brings usage below
    the new high-water mark without triggering immediate NVR-initiated deletes.
  - **Custom reserve bounds:** must be at least `67,108,864` bytes (`64 MiB`)
    and the install reserve floor, and at most `10%` of volume capacity.
- **Desired vs applied tracking.** Each row displays the desired `revision`,
  `sync_state` (`pending`, `applied`, or `refused` with `last_refusal_class`),
  `applied_revision`, `applied_at`, current `pinned_bytes` floor, and projected
  effective local window.

### 2. Archive (`?tab=archive`)

The **Archive** tab manages S3-compatible object storage destinations and binds
reusable credentials on the `RecordingArchiveSettings` singleton
(`platform.camera_recording_archive_settings`).

#### Local-only mode vs S3-compatible archive mode

- **Local-only mode (`Local only: no object storage configured`)** is a complete,
  first-class operating mode when `archive_enabled` is `false` or no active
  destination generation is selected. No S3 bucket or archive credential is
  required, and the UI presents local-only mode as normal state rather than a
  warning.
- **S3-compatible archive mode (`Local + archive`)** copies sealed NVR blocks to
  the active `ArchiveBinding` destination and records readback-verified receipts
  (`NVRArchiveReceipt`). Enabling `archive_enabled` requires an active
  destination generation.
- **Ending or clearing the active destination** while `archive_enabled` remains
  enabled displays an advisory warning: blocks registered while no destination is
  active (and unassigned quarantine copies) wait in `awaiting_binding` (pinned
  locally in `P1`), whereas blocks that already recorded a binding in retained
  history for a non-compromised reason continue archiving under their recorded
  binding.

#### ServiceRadar Cloud storage

On a hosted install ServiceRadar Cloud creates the storage and its keys and
turns uploads on. There is nothing to register or select. Until it is ready,
the settings page says **Cloud storage for your recordings is being set up**
and cameras record to the recorders. **Enable archive operations** remains
yours: if you turn uploads off, they stay off.

ServiceRadar Cloud can add buckets as your recordings grow. They are one storage
with one space limit. The recording catalog keeps which bucket holds each
recording, so playback, holds and deletion work across all of them.

#### Registering immutable `operator:<name>` destination generations

Archive destinations are immutable `ArchiveBinding` records. Registering a
destination creates `provisioning_ref = "operator:<name>"` at the next monotonic
`generation` using `ArchiveDestination` schema v2:

| Field | Validation rule | Synthetic example |
| --- | --- | --- |
| **Destination name** | `[a-z0-9][a-z0-9-]{0,62}`, persisted as `operator:<name>` | `site-a-archive` (`operator:site-a-archive`) |
| **Endpoint** | `https://<dns-name>` on port `443` (no IP literals) | `https://objects.example.com` |
| **Region** | `[a-z0-9-]{1,40}` | `example-1` |
| **Bucket** | 3..63 character DNS-compatible bucket name | `example-archive` |
| **Key prefix (`namespace`)** | 1..128 bytes of `[a-z0-9/_-]` with no leading, trailing, or empty slash segments (included in `destination_sha256`; v1 bindings retain `recordings/v1`) | `recordings/site-a` |

Existing `ArchiveBinding` generations cannot be edited or deleted
(`on_delete: :restrict` from blocks and receipts). Changing an endpoint, bucket,
region, or prefix registers a new generation while older blocks retain the
binding they were sealed under. Every operator destination displays capability
state `unqualified` -- NVR connectivity probes write and verify a deterministic
`_probe/` object to confirm network reachability, TLS trust, and bucket access,
which does not constitute storage provider qualification.

#### Binding reusable `s3_compatible` credentials

Secret key material is never entered or rendered on `/settings/recording`. Create
credentials first under **Settings -> System -> Security -> Credentials**
(`/settings/networks/credentials`) using `S3-Compatible Object Storage - Access
key` (see [Credential Management](./credentials.md#camera-archive-storage)), then
bind them by reference across three slots:

| Slot | Field | Broker purpose & HTTP verbs | Behavior when unset |
| --- | --- | --- | --- |
| **Writer credential** | `writer_credential_secret_id` | `camera_archive_write` (`PUT`, `HEAD`, `GET` on `/<bucket>/<prefix>/*`) | Archive uploads and destination probes cannot run. |
| **Reader credential** *(optional)* | `reader_credential_secret_id` | `camera_archive_read` (`HEAD`, `GET`) | Defaults to reusing the writer credential scoped down to the read-only `:reader` broker role. |
| **Retention delete credential** *(optional)* | `retention_credential_secret_id` | `camera_archive_retention` (`DELETE`, `HEAD`) | Displays `Object retention not enforced: no delete credential`; expired and capacity-reaped archive objects are **never** deleted until a retention credential is bound. |

Selecting or changing any of the three credential references requires both
`settings.recording.manage` and `settings.credentials.manage`. Administrators
with `settings.recording.manage` alone see the bound credential's redacted name
and a disabled selector explaining the missing permission. Bound credentials are
protected against deletion by `GuardCredentialDestroy` while referenced.

### 3. Storage (`?tab=storage`)

The **Storage** tab shows disk use and free space on each recorder. With an
active archive destination, it also shows how much ServiceRadar stores across
all prefixes in that bucket, or in all buckets of your ServiceRadar Cloud
storage. **Free** measures room left under the space limit.

- **Going in** averages uploads and removals over the last seven complete UTC
  days. It skips days before the first upload and counts idle days after it.
  The 30-day upload chart includes today. Choose **Show as table** to see both
  uploads and removals. Deleting footage counts as a removal on the deletion
  date and leaves the original upload total intact.
- **Heading for** estimates how much space each camera needs at its upload rate
  and retention period. The total includes footage that cannot be deleted and
  is capped at the space limit. Without a working delete credential, footage
  never expires. If uploads continue without a time or space limit, the tab
  shows **Keeps growing**. A camera with no known bitrate and less than a day of
  uploads is left out, and the tab says so. If no other camera uploads, the tab
  shows **Not known yet** and no projected cost.
- **Estimated object storage cost** appears only on self-hosted installations
  with an active archive destination. With
  [`settings.recording.manage`](./rbac-and-roles.md#camera-recording-holds-and-storage-settings),
  enter your provider's monthly price per GB in US dollars and select
  **Save price**. Clear the field and save to remove the estimate.
  The estimate uses GiB, so it can differ from a bill
  based on decimal GB. It excludes requests, downloads and minimum-duration
  charges. You see the monthly cost at today's size and at the projected size.
  For an archive that keeps growing, the second figure shows how much another
  30 days of uploads kept indefinitely would add to the monthly bill.

To control costs, set a space limit on the **Retention** tab. Shorter retention
can also reduce storage use when the delete credential works.

### 4. Cameras (`?tab=cameras`)

The **Cameras** and **Policy** selectors label missing cameras **Missing**
and omit removed cameras. To play retained footage from a removed camera,
see [Missing and removed cameras](./vantage.md#missing-and-removed-cameras).

The **Cameras** tab inspects per-camera NVR block reservations and cataloged
copy locations in keyset-paginated pages of 25 rows rendered via LiveView
streams (listing camera sources and relay-eligible stream profiles additionally
requires `devices.cameras.view`, fleet-wide or by device group):

- **Core Record (`RecordingBlock` & `RecordingCatalogEntry`):** Distinguishes
  sealed cataloged blocks from uncataloged `open_local` Core reservations and
  surfaces `RecordingBlock.reconciliation_state` (`unresolved`, `adopted`,
  `block_absent`, `unrecoverable_journal`). Core's reservation state is never
  presented as local NVR seal state.
- **Local Copy (NVR):** Shows cataloged `local_state` (`present`, `quarantined`,
  `reclaiming`, `reclaimed`, `missing`), media byte size, and fragment count.
  - **`unknown` vs `absent`:** When an uncataloged reservation's NVR lookup is
    unreachable or unavailable, the local copy is reported as **`unknown`**,
    never as missing or absent.
- **Archive Copy (Catalog & Receipt):** Shows `archive_state` (`not_required`,
  `awaiting_binding`, `pending`, `failed_retryable`, `failed_terminal`,
  `verified`, `deleting`, `deleted`, `missing`) alongside verified
  `NVRArchiveReceipt` object details (`init.mp4`, `media.m4s`, `descriptor.json`
  keys, byte lengths, SHA-256 digests, ETags, optional receipt v2 `version_id`,
  and `verified_at`).
- **Hold Pin:** Displays active `RecordingHold` pin badges (`archive` or `local`)
  or `No active hold`. Holds are placed and released on the camera Timeline
  page, not in Settings.
- **Timeline Window (Time Basis):** Shows the derived UTC wall-clock window
  tagged with `received` time basis (`uncertainty: unmeasured`) and a
  `time re-anchored` badge when receipt clock drift caused a re-anchor without a
  media gap. Quarantined entries display `Not playable (quarantined)`.

### 5. Policy (`?tab=policy`)

The **Policy** tab configures per-camera, per-profile continuous recording
intent (`CameraRecordingPolicy`, `platform.camera_recording_policies`,
`AshPaperTrail`-audited). Keeping policy in its own resource ensures camera
discovery syncs never overwrite operator recording intent.

Every policy save atomically increments `policy_revision` and acts as a
recording-plane assignment transition: existing blocks retain the `storage_id`
and `archive_binding_id` they were recorded under.

#### Policy fields

- **Camera source & relay-eligible stream profile:** Locked to one policy per
  `(camera_source_id, stream_profile_id)` pair. The form displays each profile's
  codec hint, bitrate, estimated daily storage bytes, and estimated daily block
  count. Estimates use the observed bitrate when available, then the nominal
  bitrate reported by the camera. For example, UniFi Protect's reported bitrate
  can provide an estimate before the first recording. If neither rate is
  available, the form shows `unknown until recorded`.
- **Recording mode (`mode`):** `off` (default) or `continuous`. In the policies
  table, `continuous` policies show live recorder-claim status
  (`continuous: recording` when an active non-expired recorder claim exists, or
  `continuous: not recording yet` when no recorder is currently running).
- **Assigned NVR member (`nvr_member`):** Target StatefulSet member name (for
  example `serviceradar-nvr-0`), required when `mode` is `continuous`.
- **Storage tier (`storage`):**
  - `local_and_archive` -- seals locally on the NVR spool and queues archive
    upload after sealing (default when deployment archiving is enabled).
  - `local_only` -- seals locally with `archive_state = not_required` (`PD8`).
    Allowed even when deployment archiving is enabled for other cameras; its
    blocks follow the deployment's local-only retention rules.
- **Archive retention override (`archive_retention_override_mode`):** `inherit`
  (uses deployment `archive_retention_days`), `limited` (`1..3,650` days via
  `archive_retention_days_override`), or `unlimited` (no time expiry). For
  example, a camera can record a high-bitrate main stream with a short override
  and a low-bitrate substream with long archive retention.

#### Pre-save What-If capacity and throughput preview

Changing any form input updates the **Pre-Save What-If Capacity & Throughput
Projection (`C1a`)** panel live before saving:

- **Projected local window & `time_to_full`** on the target NVR member, naming
  which bound binds first (`budget`, `max_local_age`, or `block_cap`).
- **Archive throughput (`~2x` capture rate)** needed for upload plus full
  readback verification, compared against trailing measured provider throughput
  and archive goodput.
- **Projected `blocks/day`** against the member's volume block cap (`max_blocks`).
- **Projected continuous sessions** on the target member against the session limit
  that member reports in its live status (`max_sessions`). If the limit is
  unavailable, the panel shows `limit not reported` and gives no session warning. Helm sets
  `SERVICERADAR_NVR_MAX_SESSIONS` from `nvr.maxSessions` (1 to 16 per replica, chart default 1).
- **Object effective retention & `days_to_capacity`** across policies.
- **Simulated nominal bitrate (`nominal_bitrate_kbps`, preview-only):** Enter a
  rate in `kbit/s` to model the local window, block rate, and archive throughput
  even when the profile's bitrate is unknown. The simulated value is never saved.

Non-blocking advisory warnings highlight if the projected low-water window drops
below the window alert threshold, sessions exceed `max_sessions`, required
provider throughput exceeds measured throughput, the volume block cap binds
before bytes, or `local_only` is chosen without a confirmed
`local_only_full_policy`.

### 6. Retention (`?tab=retention`)

The **Retention** tab manages deployment-wide local and object-tier retention on
`RecordingArchiveSettings`, displays live CNPG usage and `RetentionCalculator`
projections, provides an interactive What-If rate/spool simulator (`camera_count`,
`nominal_bitrate_kbps` with the `1.02` CMAF packaging factor, and
`local_budget_gib`), and previews eviction consequences before saving. Every
optional limit is stored as an explicit `mode + value` pair enforced by SQL
`CHECK` constraints -- `NULL` never stands in for a hidden default or sentinel
number. The tab remains fully usable when object storage is disabled (`Not used:
local only`).

#### Local tier watermarks and maximum local age ceiling

Local NVR storage acts as a capacity-driven cache rather than a minimum-duration
guarantee:

- **Watermarks:** Space eviction begins when usage reaches
  `local_high_water_percent` (default `90%`, bounds `50..95%` of the member's
  applied budget) and evicts oldest space-evictable blocks first until usage
  reaches `local_low_water_percent` (default `80%`, bounds
  `40..(high_water - 5)%`).
- **Maximum local age ceiling (`max_local_age_mode` + `max_local_age_seconds`):**
  Defaults to `limited` at `86,400` seconds (`24` hours), configurable across
  `3,600..315,360,000` seconds (`1` hour to `10` years) or `unlimited` (`No
  limit`). This is an **upper ceiling** ("keep at most this long locally"), never
  a minimum floor: high-water space eviction can reclaim archive-verified local
  blocks earlier when disk usage requires it.
- **Effective local window alert (`local_window_alert_mode` +
  `local_window_alert_seconds`):** Defaults to `enabled` at `3,600` seconds (`1`
  hour, bounds `60..31,536,000` s) or `disabled`; warns when the low-water
  effective window drops below the threshold.
- **Never evicted automatically:** Unarchived, deleting, or missing-archive
  blocks (`kind (c)`), unreconciled disk blocks (`P2`), local-pinned held blocks
  (`P4`), and quarantined blocks (`row (q)` / `P5`) are never selected by space
  or age eviction.

#### Local-only mode full policy (`local_only_full_policy`)

Blocks recorded with `archive_state = not_required` (`kind (b)` local-only
footage) never reuse `max_local_age_seconds`. Instead, they follow dedicated
local-only settings:

- **`stop_when_full` (default behavior when unset):** Local-only blocks are
  pinned in `P3` and never evicted for space; when the member's spool budget
  fills, new capture admission stops and records a gap.
- **`overwrite_oldest` (confirmed ring buffer):** Evicts the oldest unheld
  local-only blocks from high water down to low water alongside `kind (a)`
  blocks. Because no archive copy exists, saving `overwrite_oldest` requires
  ticking an explicit confirmation checkbox, recording
  `local_only_full_policy_confirmed_by_id` and
  `local_only_full_policy_confirmed_at` in CNPG.
- **Local-only target alert & age ceiling:** `local_only_target_mode` (`target`
  default `604,800` s / `7` days, bounds `3,600..315,360,000` s, or `none`)
  alerts when the ring-buffer window shrinks below target;
  `local_only_max_age_mode` defaults to `unlimited` (`Keep until the volume is
  full`) or `limited` (`3,600..315,360,000` s).

#### Application-managed object retention and object-tier byte budget

ServiceRadar enforces archive expiry in the application. It uses the
`:retention` (`DELETE`, `HEAD`) credential role and commits each deletion
decision under a CNPG catalog lock after checking for evidence holds. Configure bucket
lifecycle rules on the storage provider **only** for aborting incomplete
multipart uploads and expiring `_probe/` connectivity-test objects -- never on
the recorded footage prefix.

- **Object archive retention (`archive_retention_mode` +
  `archive_retention_days`):** Defaults to `limited` at `30` days (bounds
  `1..3,650` days) or `unlimited` (`No limit`). Setting a limited archive
  retention shorter than a limited maximum local age displays a non-blocking
  **Single-copy local tail warning** (archive objects will expire before local
  copies age out).
  - `ArchiveRetentionJob` on `core-elx` runs every 5 minutes and handles at
    most 500 entries per pass. It resumes interrupted deletions first, then
    selects expired copies in order of `archived_at`, oldest first. A camera's
    retention override wins over the deployment setting, and a plan maximum
    caps both. **With a delete credential configured, shortening retention
    makes newly expired archive copies eligible for permanent deletion
    starting with the next pass.** Review existing retention settings before
    upgrading because expiry also applies to copies already in the bucket.
  - Before starting a deletion, the job checks that every object exists and
    matches its archive receipt (ETag and length). An absent or mismatched
    object marks the copy `missing` without deleting the remaining objects.
    When resuming a committed deletion, the job can accept objects that are
    already absent. A copy is marked `deleted` only after `HEAD` confirms that
    every object is gone. The bucket must answer
    `404` for a missing object: AWS S3 does so only if the credential may also
    list the bucket (`s3:ListBucket`), and answers `403` otherwise, which leaves
    the copy in `deleting`.
  - On a versioned bucket the credential also needs permission to delete object
    versions (`s3:DeleteObjectVersion` on AWS S3). The job deletes and confirms
    absence of the exact version when a version ID is available. A delete
    marker cannot confirm deletion.
  - A delete the provider refuses (object lock, legal hold or missing
    permission) is shown as `Delete blocked by provider` and retried daily. The
    copy stays `verified` if no object was deleted yet. If some were, it stays
    `deleting` and its archive copy can no longer be played.
  - Held recordings, quarantined recordings and local copies are never deleted
    by this job. Nothing is deleted while the deployment recovery gate is closed,
    and a pass that is running when it closes stops before the next delete.
    A deployment without a recovery gate can run retention.
- **Optional space limit (`C3a`):** Self-hosted installations default to **No
  limit**. To set a limit, choose **Limited** under **Space limit**, enter at
  least 1 GiB, and choose what happens **When space runs out** before saving.
  The field displays up to two decimal places. The limit is stored in bytes
  (`object_budget_bytes`) and the mode in `object_budget_mode`. The choices
  **Overwrite the oldest footage** and **Pause uploads and keep new footage on
  the recorders** set `object_capacity_policy` to `reap_oldest` and
  `stop_archiving`, respectively. The watermarks are
  `object_high_water_percent` (default `90%`,
  `50..95%`) and `object_low_water_percent` (default `80%`, `40..(high - 5)%`).
  On hosted installs, the applied storage entitlement
  sets the limit and policy. Until it applies, or if recordings are disabled,
  uploads wait and no footage is deleted for capacity.
  - `stop_archiving` (default behavior when unset): holds archive upload jobs
    when the next block would exceed the limit. Local recording continues.
  - `reap_oldest`: deletes only the **archive** copies of the oldest unheld
    blocks from high water down to low water, keeping any local copy on disk.
    On self-hosted installs, this requires explicit confirmation
    (`object_capacity_policy_confirmed_by_id` and
    `object_capacity_policy_confirmed_at`) acknowledging that later local
    eviction of reaped blocks removes the last copy. `ArchiveRetentionJob` does
    this in the same 5-minute pass, after the expired copies, so it needs the
    delete credential too. Without one, uploads pause when the archive is full.
  - **Space is the hard limit and the retention days are a goal inside it.** When
    the chosen days need more space than the limit, footage is overwritten early
    (`reap_oldest`) or uploads pause (`stop_archiving`).
  - **Before upgrading, review any existing limited budget with `reap_oldest`
    confirmed.** With a delete credential in place, the next pass can permanently
    delete the oldest eligible footage if usage is at or above high water.
    There is no waiting period after a warning.
  - Expiry and overwriting share the pass limit. Each pass starts new capacity
    deletions only at or above high water and works toward low water.
  - Concurrent uploads can exceed the limit by the few blocks already in flight.
  - Held recordings, quarantined recordings and copies the provider refuses to
    delete are never overwritten. When they alone reach high water, uploads pause.
- **Space warnings:** `ArchiveCapacityAlertsJob` checks the archive every 5
  minutes, even without a delete credential or while the recovery gate is closed.
  Active warnings are shown above every tab of `/settings/recording` and
  on the **Health** tab, and clear by themselves:

  | Check (`storage.recordings.`) | Raised when |
  | --- | --- |
  | `object_capacity_binds` | the archive cannot hold the selected retention period (excludes `unlimited`) |
  | `object_days_to_capacity` | under 7 days until the space is used up (critical under 2) |
  | `object_used_percent` | 75% used (critical at 90%) when the policy is not `reap_oldest` or the delete credential is missing |
  | `object_held_exceeds` | recordings that cannot be overwritten reach high water |
  | `object_archive_paused_capacity` | uploads pause because a full-size recording block (16 MiB) no longer fits, or held recordings fill the space |
  | `object_overage_active` | a metered plan is above its included space |
  | `archive_missing`, `held_archive_missing` | archived copies are gone or were changed |
  | `archive_delete_blocked` | the provider has refused a delete for over a day |

  Each pass that overwrites footage also publishes one OCSF event
  (`camera_archive_overwritten`) with the copies and bytes deleted, and the limit
  and settings revision each deletion was decided under.
- **Same-bucket usage accounting:** Active archive usage (`archive_used_bytes`)
  and `non_reapable_bytes` (held archive copies, `blocked_by_provider` entries,
  `_quarantine/` objects and uploads with a verified receipt but no matching
  catalog entry) are summed
  across **all retained `ArchiveBinding` generations sharing the active
  `{endpoint, bucket}`**, regardless of key prefix. Buckets that ServiceRadar
  Cloud added to the same storage count together, and the oldest footage is
  overwritten first whichever bucket holds it. Bytes retained outside that
  active storage are displayed separately and excluded from the active budget.
  Uploads still in flight are shown beside usage and do not count toward it.
- **How usage is kept:** ServiceRadar keeps a running total for each archive
  destination and camera stream, changed together with the recordings it counts,
  and uploads and deletions per hour for 40 days. Upload rates over 24 hours and
  7 days therefore start on the hour. `ArchiveTotalsRecountJob` counts every
  stream again once a day. If a total is wrong, the job corrects it, logs it and
  publishes an OCSF event (`camera_archive_totals_corrected`). Receipts without a
  catalog entry are counted by this job only, so a new one is included within a
  day.

#### Hold pin rules (`PD5`) and `local_only_after_archive` semantics

- **`PD5` hold pin rule:** An active `RecordingHold` guarantees at least one
  verified copy without letting multi-week investigations exhaust hot NVR disks:
  - When a covered block has `archive_state = verified`, the hold pins the
    **archive** copy (counted in `non_reapable_bytes`), leaving its **local**
    copy evictable by local watermarks and `max_local_age`.
  - In local-only mode, while a block is still unarchived, if the archive copy
    was already deleted before the hold was placed, or if a held archive copy
    becomes `missing`, the hold pins the **local** copy (`P4`). When an
    unarchived held block later reaches `verified`, the pin moves atomically to
    the archive copy.
  - If `non_reapable_bytes` reach object high water, new archive uploads pause
    and raise an alert while local capture continues.
- **`local_only_after_archive`:** When time-based object retention or
  `reap_oldest` deletes an archive copy (`archive_state = deleted`, with
  `archive_deleted_reason` set to `object_retention`, `object_capacity`, or
  `operator`), any remaining local NVR copy becomes **local only after archive
  expiry/reaping** (`kind (a)`). It is **never** counted as unarchived, is
  **never** re-archived automatically (preventing upload loops), and remains
  evictable under local watermarks and `max_local_age`. The Retention tab
  reports total `Local only after archive` bytes and the timestamp of the oldest
  such block.

### 7. Health (`?tab=health`)

The **Health** tab aggregates live CNPG backlog, capacity, reconciliation,
disposition, gap, and alert state across NVR storage members:

1. **Archive Upload Backlog:** Counts and bytes of unarchived catalog entries
   (`awaiting_binding`, `pending`, `failed_retryable`, and `failed_terminal`),
   pinned in `P1`, plus the oldest unarchived block age (`1` hour alarm
   threshold).
2. **Per-Storage Local Capacity & Effective Window:** Per `storage_id`
   (`00000000-0000-4000-8000-000000000011`), shows the calculated effective
   local window (`local storage holds about ...`) and binding bound (`budget`,
   `max_local_age`, or `block_cap`), present local bytes/blocks, disjoint `C1a`
   pinned bytes (`P1` unarchived/deleting/missing + `P2` unreconciled + `P3`
   pinned local-only + `P4` local-pinned holds + `P5` quarantined),
   pinned-growth `time_to_full`, assigned continuous camera count, and live
   disk/ledger status (`unknown until NVR /v1/status reports` until the member
   status endpoint answers).
3. **Core Reservations Without a Recording:** Counts `RecordingBlock` rows by
   `reconciliation_state` (`unresolved`, `block_absent`, and
   `unrecoverable_journal`), plus 24-hour `RecordingDisposition` step and
   failure totals.
4. **Unattributable / Quarantined Blocks (`local_state = quarantined`):** Blocks
   whose journal could not be recovered (`unrecoverable_journal`), that lacked
   Core reservation/PD1 continuation authority (`unattributable`), or whose
   unverified archive binding lacked history or was ended as compromised
   (`binding_without_history`, `binding_compromised`) are isolated in `row (q)`
   (`P5`) and excluded from playback and automatic eviction. The list shows the
   latest 100, with the full count beside it. Operators with
   `settings.recording.operate` have two audited actions:
   - **Export / Preserve Intent** -- records an audited preservation/export
     operation for inspection.
   - **Audited Delete Intent** -- requires ticking an explicit confirmation
     checkbox (with an optional audit note) to record a permanent
     `operator_quarantine` `RecordingDisposition` delete intent.
5. **Missing Archive Copies (`archive_state = missing`):** Lists catalog entries
   whose archive object was found absent or altered (raising `archive_missing`,
   plus critical `held_archive_missing` if covered by an accepted hold). The
   list shows the latest 100, with the full count beside it.
   Operators with `settings.recording.operate` can:
   - **Re-archive** *(offered when `local_state` is `present` or `quarantined`)*
     -- queues a transition-8 re-archive under the entry's recorded binding. A
     re-archive never trusts a retained local receipt; it succeeds only when
     local digests match the frozen descriptor (or quarantine receipt), `HEAD`
     confirms the bucket objects are absent, the recorded binding remains in
     non-compromised history, and fresh `PUT` + readback verification pass.
   - **Accept Archive Loss** -- records an audited `archive_loss_accepted`
     disposition (with optional operator note) and transitions `archive_state`
     to `not_required` (leaving `local_state` unchanged, so a quarantined entry
     remains `quarantined`). **When an active hold covers the entry, accepting
     archive loss additionally requires `devices.cameras.recordings.hold`.**
6. **24-Hour Recording Gaps & Active Health Alerts:** Summarizes trailing
   24-hour and open `RecordingGap` rows by reason, alongside deduplicated,
   auto-clearing `TripwireHealth` / `HealthTracker` checks (`storage.recordings.*`
   and `nvr.*`).

---

## Unified timeline playback and holds (`/cameras/:camera_source_id/recordings`)

Opening `/cameras/:camera_source_id/recordings` requires
[playback access](./rbac-and-roles.md#recording-metadata-and-footage)
to that camera. No database queries run during
disconnected LiveView mount, and every LiveView event and HTTP media request
re-verifies active user permissions and camera scope before releasing data.

### Timeline mode vs Published (`ArchiveUploads`) mode

The page header provides a mode toggle between two distinct recording catalogs:

- **Timeline (`?mode=timeline`):** Selected automatically whenever the camera
  has any `RecordingCatalogEntry`, `RecordingGap`, `RecordingHold`, or
  `CameraRecordingPolicy` rows (`RecordingTimeline.has_timeline_data?/2`). Plays
  across consecutive NVR blocks from local NVR storage (through the opt-in NVR
  read listener) and, once an archive reader is installed, from verified
  object-archive copies.
- **Published (`?mode=published`):** Lists single-block recordings published
  through the legacy `ArchiveUploads` workflow
  (`/api/cameras/:camera_source_id/recordings/:id/playlist.m3u8`), labelled
  explicitly so operators never confuse `ArchiveUploads` publication times with
  NVR catalog receipts. When opened without an explicit `mode` parameter and the
  published list is empty and idle, live refresh switches automatically to
  **Timeline** mode once timeline data arrives without interrupting active
  published browsing or playback.

### Coverage bar, time basis, and playback controls

In **Timeline** mode, `/cameras/:camera_source_id/recordings` renders a 3-pane
workspace above the **Detections & Clips** strip:

- **Camera switcher (left rail):** Server-side paginated (`20` cameras per
  page) and searchable (by display name, vendor, vendor camera ID, availability
  status, assigned agent ID, or `site` metadata) RBAC-scoped camera list with
  the active camera pinned at the top and a mobile **Cameras** drawer toggle.
- **Vertical timeline scrubber (middle rail):** Aggregates non-quarantined
  catalog blocks and gaps into bounded buckets (`120` in the UI; up to `1,440`
  buckets across at most `31` days via the API) ordered newest-at-top to
  oldest-at-bottom. Clicking anywhere on the rail (`CameraVerticalTimeline`
  hook) seeks to that wall-clock timestamp and focuses playback around it,
  while dedicated detection and semantic hit markers on the rail remain
  individually clickable. Controls above and below the rail provide a **LIVE**
  link, **Latest** jump, `+`/`-` zoom controls, coverage spans (`15m`, `1h`,
  `6h`, `24h`, `7d`), **Newer** / **Older** window steps, a timezone-aware
  date/time jump form, a collapsible **Gaps** panel (showing per-reason summary
  counts and newest-first gaps paginated at `10` per page), and a collapsible
  **Legend** panel.
- **Main video stage (right pane):** Full-stage 16:9 HLS player
  (`CameraTimelinePlayer`) with stream profile filter, playback source selector
  (`Auto`, `Local`, or `Archive`), **Refresh**, compact transport controls
  (`-10s`, `Play`/`Pause`, `+10s`, elapsed/total time, `Serving:` copy badge,
  `Mute`/`Unmute`, `Fullscreen`, `AI boxes: On/Off`, and `Retry playback`),
  inline semantic clip search, and a **Manage / Holds** slide-over drawer
  trigger showing the recorded hold count.

The vertical coverage rail uses eight states:

| Coverage state | Meaning |
| --- | --- |
| **Local + archived** (`local_and_archived`) | Present on the owning NVR spool and verified in object archive storage. |
| **Archive only** (`archive_only`) | Local copy reclaimed or absent; plays once an archive reader is installed (otherwise shows `Archive playback not available yet`). |
| **Pending archive** (`pending_archive`) | Present locally (`awaiting_binding`, `pending`, `failed_retryable`, `failed_terminal`, `deleting`, or `missing`); playable from the local copy while pinned in `P1`. |
| **Local-only footage** (`local_only`) | Recorded under a `local_only` policy or with archiving disabled (`archive_state = not_required` with no archive binding). |
| **Local only (archive expired/reaped)** (`local_only_after_archive`) | Archive copy was deleted by object retention or capacity reaping while the local NVR copy remains present and evictable under local retention. |
| **Gap** (`gap`) | Recorded `RecordingGap` interval displaying its reason (for example `nvr_refused`, `incomplete_tail`, `block_absent`, `keyframe_wait`, or `quarantined`) and open/closed timestamps. Quarantined entries are never playable and appear as a `quarantined` gap only when both camera and media interval are known. |
| **Not scheduled** (`not_scheduled`) | No continuous recording policy covered the interval. |
| **Deleted by retention** (`deleted_by_retention`) | Local copy reclaimed and archive copy deleted (or `not_required`). |

Above the video stage, badges and banners surface timing and durability provenance:

- **Explicit `received` time basis:** Displays
  `Time basis: received (uncertainty: unmeasured)`. Wall-clock positions are
  based on receipt at `core-elx`. For a bounded capture, the window starts when
  the relay inbox admits the first access unit and spans the sealed descriptor's
  media duration. If the NVR skips leading units while waiting for a keyframe,
  the displayed start precedes the first retained sample by the skipped duration.
- **Clock re-anchor markers (`Clock re-anchored`):** Marks points where receipt
  clock drift triggered a timeline re-anchor without a media gap; individual
  re-anchor timestamps and catalog blocks in the span are listed in the
  **Manage / Holds** slide-over drawer.
- **Live recorder status badge & empty states:** When a `continuous` policy is
  configured, the banner reports **`Recording`** (active non-expired recorder
  claim) or **`Continuous policy set: not recording yet`** (no active recorder
  claim), and the empty state distinguishes a running recorder with no sealed
  blocks yet from a policy with no active recorder. Windows containing only
  verified archive copies (or `Archive` source mode) display
  **`Archive playback not available yet`** until an archive reader is installed.
- **Adjacent-window loading:** Each HLS VOD playlist covers up to `60` minutes
  (`2,048` segments). As playback nears the end of the active window, the
  `CameraTimelinePlayer` hook automatically advances into the adjacent window.
- **Live timeline refresh:** Connected `/cameras/:camera_source_id/recordings`
  sessions subscribe to per-camera `ServiceRadar.Camera.RecordingPubSub`
  updates (`camera:recordings:<camera_source_id>`, coalesced with a `500 ms`
  debounce) alongside a `15 s` periodic fallback tick. Newly sealed blocks
  (`:block_cataloged`), archive copy-state transitions (`:archive_verified`,
  `:archive_failed_terminal`), holds, and event clips appear automatically
  without manual refresh and without interrupting active HLS playback: the
  active playback window (including any user-selected window or clip) and
  current playlist path stay intact while coverage, adjacent-window
  availability, and clips update in place. Transient refresh errors keep active
  playback running and retry on the next tick, while fatal authorization or
  not-found errors tear down live refresh until the view recovers.

### Detections & Clips strip, unified camera events, and timeline noise control

In **Timeline** mode, `/cameras/:camera_source_id/recordings` projects a
server-side paginated slice of event clips for the active coverage window and
stream profile via `RecordingEventClips.list_page/3`. It combines three signal
sources on one timeline:

1. **Visual AI detections** (when the commercial ServiceRadar Vantage addon is
   enabled): `Person`, `Vehicle`, `Animal`, `Package`, and `Motion` clips.
2. **Camera & custom SDK OCSF events** (loaded via
   `ServiceRadar.Camera.TimelineEventLoader` from StarRocks `events` when
   StarRocks is enabled, or CNPG `platform.ocsf_events` otherwise):
   - **Custom SDK (`custom_detection`, Smart):** Vantage SDK detections
     (`camera_analysis_result.v1`, `log_name: "camera.analysis.detection"`),
     such as warehouse PPE compliance violations (`PPE Missing: Hard Hat`).
   - **Camera Events (`camera_event`, Basic):** Camera MQTT (`mqtt_events`),
     VAPIX (`vapix_events`), and other camera-attributed plugin OCSF events
     (excluding internal `camera.relay.*` control events) matched by
     `device_uid` or `camera_source_id`.
3. **Recording fallback segments** (`recording`, Basic): Playable
   non-quarantined `RecordingCatalogEntry` blocks not covered by another clip.

To keep timelines legible on high-traffic cameras (for example, a mall or lobby
camera that sees people continuously), three noise-control layers apply
together:

- **Server-side burst coalescing:** Rapid Visual AI observations within `8 s`
  and repeated camera/SDK events with the same `{source_kind, label_key}` within
  `15 s` coalesce into a single clip carrying an `occurrence_count` badge
  (for example `4x`).
- **Interactive & per-camera visibility filters:** The filter bar above the
  clips grid provides source-layer toggles (`Visual AI`, `Custom SDK`, `MQTT`,
  `VAPIX`, `Plugin`), a minimum severity threshold (`All`, `Low+`, `Med+`, `High+`), and
  dynamic clickable label chips (`Person`, `PPE Missing: Hard Hat`, `Motion`,
  and any custom label observed in the window). Filters can be shared via URL
  query parameters (`sources`, `muted_sources`, `muted_labels`, `min_severity`),
  and operators with recording/zone edit permissions can click **Save as camera
  default** to persist per-camera `timeline_visibility` defaults in camera
  source metadata (preserved across vendor inventory polls). Timeline muting
  affects only timeline visibility -- it never suppresses event ingestion, SRQL
  queries, or alert rules.
- **Resolution-aware timeline clustering:** On both the vertical timeline rail
  and the horizontal playback scrubber, dense adjacent markers merge into
  deterministic clusters showing a count badge (capped at `99+` on the vertical
  rail, with exact counts in tooltips) and highest-severity color instead of
  silently dropping markers. On playback windows longer than `2` minutes, the
  horizontal scrubber bounds non-motion cluster widths so dense events never
  chain into a solid bar and buckets dense timed-label metadata markers into
  compact ticks carrying occurrence counts in tooltips. Clicking a single marker
  opens the clip modal (with a direct **Inspect event** link to
  `/events/:event_id` and optional bounding-box overlay when `event_id`/`bbox`
  is present); clicking a clustered rail badge zooms the timeline into that
  cluster's time span.
- **Server-side mode/category filters & pagination:** The **Detections & Clips**
  strip provides a `Smart` / `Basic` / `All` mode toggle and category filter
  chips (`All`, `Person`, `Vehicle`, `Animal`, `Package`, `Custom SDK`,
  `Events`, `Motion`) displaying full-window counts. Changing any filter or page
  reloads a bounded page of `12` cards (`2` rows x `6` cards on desktop; up to
  `48` via `RecordingEventClips.list_page/3`) with `Prev` / `Page X / Y` /
  `Next` controls, and a zero-match filter shows a **Reset filters** action.
- **Click-to-jump playback:** Selecting a smart, camera event, or motion clip
  card focuses playback on `[start - 5 s, end + 10 s]` (clamped to coverage
  bounds and the `60`-minute playlist limit), seeks to the clip's peak
  timestamp, and renders frame or custom `bbox` overlays when available.
  Selecting a `Recording` fallback segment card focuses playback on the
  segment's exact `[start, end]` window without lead-in/lead-out padding.

### Timeline HTTP API, copy resolution, and read bounds

All timeline endpoints enforce `X-Content-Type-Options: nosniff` and reject
client-supplied provider URLs or object keys. Coverage, playlist, init,
fragment, and error responses enforce `Cache-Control: private, no-store`, while
successful `200` thumbnail responses return `Cache-Control: private,
max-age=300`. Playlist, init, and fragment endpoints forbid HTTP `Range` headers
(`400 invalid_request`):

| Endpoint | Purpose & limits |
| --- | --- |
| `GET /api/cameras/:camera_source_id/timeline?from=&to=&profile=` | Returns coverage buckets (`1..1,440`), non-quarantined blocks, gaps, holds, and clock re-anchor markers for spans up to `31` days (`416 recording_window_not_satisfiable` if exceeded). |
| `GET /api/cameras/:camera_source_id/timeline/playlist.m3u8?from=&to=&profile=&source=` | Emits an HLS v7 VOD playlist for windows up to `60` minutes and `2,048` segments (`EXT-X-MAP` deduplicated per `init_sha256`, `EXT-X-DISCONTINUITY` across init/epoch/gap boundaries, `EXT-X-PROGRAM-DATE-TIME`), and writes one `RecordingAccessAudit` row. |
| `GET /api/cameras/:camera_source_id/timeline/blocks/:entry_id/init?source=` | Serves verified CMAF initialization bytes (`<= 1 MiB`) with `Content-Type: video/mp4` and `X-Recording-Copy`. |
| `GET /api/cameras/:camera_source_id/timeline/blocks/:entry_id/fragments/:index?source=` | Serves verified fragment `0..4095` (`<= 4 MiB`) with `Content-Type: video/mp4` and `X-Recording-Copy`. |
| `GET /api/cameras/:camera_source_id/timeline/thumbnails/:kind/:id.jpg` | Serves a bounded JPEG clip thumbnail (`<= 64 KiB`, `Content-Type: image/jpeg`, `Cache-Control: private, max-age=300`) for a playable non-quarantined `block` (`RecordingCatalogEntry`) scoped to `:camera_source_id` (`:id` accepts `<uuid>` or `<uuid>.jpg`). Returns `400 invalid_request` on invalid kind/UUID and `404 thumbnail_not_found` when absent, cross-camera, quarantined, or purged on terminal retention deletion. |

#### Camera snapshots

Use `GET /api/cameras/:camera_source_id/snapshot` to request a still without
opening a live stream. You need [live access](./rbac-and-roles.md#live-camera-video)
to that camera. ServiceRadar considers recording thumbnails only if you also
have [playback access](./rbac-and-roles.md#recording-metadata-and-footage)
to the same camera.

For those viewers, ServiceRadar returns a recording thumbnail less than 5
minutes old immediately. Otherwise it returns the newest image the viewer can
access from the recording thumbnails and the cached edge still. Images older
than 24 hours are excluded. If the selected image is at least 5 minutes old or
no image is available, ServiceRadar requests a still from the agent in the
background, subject to the limits below. The response never waits for it.

A `200` response contains a JPEG with `Cache-Control: private, no-store`.
`X-Camera-Image-Source` identifies how to interpret `X-Camera-Captured-At`:

- `recording` uses the start of the recording block on the timeline.
- `cache` uses the time core processed the agent result. The camera clock is
  not used.

Errors return JSON. An unknown camera or one outside your live access returns
`404`. A removed camera within your scope
returns `409 camera_retired`. For a known camera with no eligible image, look
for `404` with `error` set to `snapshot_not_available`. The body includes
`availability_status` and a `reason`. Follow `Retry-After` before polling again
(5 seconds for `pending`, 60 seconds for other reasons). Each poll counts
toward the [snapshot request budget](./api-reference.md#rate-limits).

A live relay alone cannot supply a still. An unrecorded camera needs a plugin
that can retrieve one.

Replicas share one cached still per camera in CNPG. An hourly job removes
expired images. No Helm setting is required.

Upgrade core before web-ng and the agents. Older core workers can store image
data in operator-readable command results. Updated core strips the image before
storing or broadcasting the result. Plugins report failures by class and omit
addresses, credentials and vendor error text from their responses.

Upgrade the camera plugins before requesting stills. An older plugin may
run inventory, including a controller
sign-in, on the first request. The agent remembers unsupported plugin content
until it restarts or the plugin changes.

The agent runs the plugin assignment that discovered the camera, with that
assignment's stored credential, and the plugin reads one image of at most 256
KiB from the UniFi Protect snapshot API or VAPIX `jpg/image.cgi`. A camera is
asked at most once a minute, and at most once every 5 minutes after it answers
or fails, however many viewers there are. An agent too busy to ask the camera
in time is tried again after the minute. Reasons a client may show include:

| Reason | Meaning |
| --- | --- |
| `pending` | The camera is being asked. Ask again shortly. |
| `camera_missing` | The vendor system no longer reports the camera. |
| `agent_offline` | The camera's agent was not connected when it was last asked. |
| `agent_upgrade_required` | The agent is too old to fetch a still. |
| `snapshot_unsupported` | No plugin assignment can fetch one, or the plugin is too old (needs AXIS camera 0.2.1 or UniFi Protect camera 0.1.6). |
| `api_key_required` | The UniFi Protect assignment signs in with a username and password. Give it an API key. |
| `authentication_failed` | The camera or controller refused the credential. |

#### Source modes, SHA-256 verification, and `X-Recording-Copy`

- **`source=auto` (default):** Attempts a `present` local NVR copy first (`2 s`
  timeout) via `CameraTimelineReader.NVRLocal` (configured by
  `SERVICERADAR_NVR_READ_CLIENT_CONFIG_FILE` and
  `SERVICERADAR_NVR_READ_CLIENT_TOKEN_FILE`, or Helm `nvr.read.enabled`). When
  an archive reader is installed (`CameraTimelineReader.Archive`, configured by
  `SERVICERADAR_TIMELINE_ARCHIVE_READER_CONFIG` or Helm `archiveReader.enabled:
  true` with `archiveReader.mode: perRequest`; see
  [Separate archive reader installation](https://github.com/carverauto/serviceradar/blob/staging/docs/archive-init-storage.md#separate-archive-reader-installation)),
  falls back automatically to a `verified` archive copy on timeout,
  unavailability, or not-found. Until an archive reader is installed, the
  Timeline UI requests `source=local` in `Auto` mode; direct API requests for
  archive-only entries return `409 archive_playback_not_available`, while a
  local read failure on an entry with an archive copy returns the local error
  (`409 recording_unavailable` on not-found, `409 recording_integrity_failed`
  on mismatch, `503 recording_read_unavailable` on reader unavailability).
- **`source=local` / `source=archive` (forced source):** Reads **only** the
  requested copy and never falls back (`409 recording_unavailable` when absent,
  or `409 archive_playback_not_available` for `source=archive` when no archive
  reader is installed).
- **Cryptographic digest verification:** Before releasing any init or fragment
  bytes, `CameraTimelineReader` verifies exact byte length and lowercase SHA-256
  against the block's frozen descriptor, and `CameraTimelineMedia`
  re-checks user permissions and camera scope. If a local read fails SHA-256 or
  length verification, the corrupt bytes are discarded, the catalog entry's
  local copy is marked `missing` (`local_integrity`), and `auto` mode falls back
  only if a `verified` archive copy exists (otherwise returning `409
  recording_integrity_failed`).
- **`X-Recording-Copy` response header:** Every `200` init/fragment response
  includes `X-Recording-Copy: local`, `X-Recording-Copy: local; provisional`, or
  `X-Recording-Copy: archive`. The player's live `Serving:` indicator shows
  only the serving copy (`local` or `archive`).
- **Bounded in-flight read admission (`CameraTimelineAdmission`):** Enforces
  non-queuing ETS counters of at most **`4` concurrent init/fragment reads per
  playback session** (`{user_id, camera_source_id}`) and **`64` concurrent reads
  per `web-ng` node**. Excess requests return `503 Service Unavailable` with
  `Retry-After: 1` and `{"error": "playback_capacity_exhausted"}`.

### Append-only access audit (`RecordingAccessAudit`)

Every issued playlist window and every hold placement or release appends an
immutable row to `platform.camera_recording_access_audits` (`event_kind` in
`playlist_window`, `hold_placed`, `hold_released`), recording the actor ID,
camera, stream profile, `[window_start_us, window_end_us)`, `source_mode`,
`time_basis`, segment count, and metadata. Database triggers refuse `UPDATE` and
`DELETE` on audit rows. Individual fragment fetches are covered by their issued
playlist window rather than writing per-fragment rows.

### Signed recording receipts

When the optional Integrity lookup is enabled, the badge beneath the camera
name summarizes catalog blocks in the visible timeline window. In production,
**Secured by Integrity** means every block in that nonempty window selection
has a matching signed receipt. Partial coverage shows the number of confirmed
blocks out of the total. Shorten the window if it contains more than 8,192
catalog blocks.

In a test installation, neutral timeline marks and per-block labels identify
test receipts. For multi-block selections with matches, the timeline and holds
drawer show the covered count out of the total, including for partial coverage.
A successful lookup with zero matches for a nonempty window shows **No test receipts**.
**Integrity unavailable** means the lookup could not be completed.
Test receipts never earn a secured badge.

For other cameras, the switcher checks only the newest eligible catalog block
for that camera. A match shows **Latest available block secured** in production
or **Test receipt for latest block** in a test installation. The block must
have a recording ID, positive duration, and either a present local copy or a
verified archive, and it must be free of quarantine. Each badge applies only
to the block that matched.

The receipt line beside the recording track marks confirmed intervals and
excludes gaps and overlaps with unconfirmed blocks. Open **Manage Holds &
Catalog** to see which individual blocks have matching receipts. Holds preserve
footage independently of signing. Live video and unrecorded intervals fall
outside receipt coverage. Playback remains available if the receipt lookup
fails. Use the offline verifier to check exported bytes.

### Placing and releasing investigation and export holds

With the [required hold permissions](./rbac-and-roles.md#recording-holds),
you can place and release holds in the
**Manage / Holds** slide-over drawer (**Manage Holds & Catalog**) on
`/cameras/:camera_source_id/recordings`:

1. Click **Manage / Holds** below the video player to open the slide-over
   drawer. The **Start** and **End** date/time inputs (in your user timezone)
   are pre-filled from the active playback window; you can also choose a quick
   preset (`Current window`, `Last 15m`, `Last 1h`, `Last 24h`) or enter
   explicit bounds.
2. Choose **Hold kind** (`Investigation` or `Export`), enter a required ticket
   or incident **Reason**, and click **Place hold**.
3. `RecordingHolds.place_hold/2` locks intersecting non-quarantined
   `RecordingCatalogEntry` rows (`SELECT ... FOR UPDATE` in primary-key order)
   in one transaction with `RecordingHold` and `RecordingAccessAudit`, applying
   the `PD5` pin rule (`Pinned: archive` when verified, otherwise `Pinned:
   local`). Any block that already had an in-progress deletion with no surviving
   pinnable copy is recorded in `unavailable_blocks` (`unavailable, deletion in
   progress`) and flagged on the hold card.
4. Holds never expire automatically on disconnect, policy edits, or disk
   pressure. To release a hold, enter an optional release note on the accepted
   hold card and click **Release**.

---

## RBAC permissions summary

See Roles & Permissions for [live camera access](./rbac-and-roles.md#live-camera-video),
[playback and holds](./rbac-and-roles.md#camera-recording-holds-and-storage-settings),
and [recording settings and archive credentials](./rbac-and-roles.md#camera-recording-and-storage-settings).

---

## Operational note: immediate control-plane enforcement vs runtime workers

When operating `/settings/recording` and `/cameras/:camera_source_id/recordings`,
distinguish between control-plane state enforced immediately in CNPG/`web-ng`
and background runtime workers in `core-elx` and `serviceradar-nvr`:

- **Enforced immediately in CNPG and `web-ng` today:**
  - All RBAC checks, split-duty credential authorization, `GuardCredentialDestroy`
    protection across writer/reader/retention slots, and immutable
    `ArchiveBinding` v2 destination registration.
  - Auditing and SQL constraints on `CameraRecordingPolicy`,
    `NVRStorageSettings` (`pinned_bytes + 32 MiB` floor), and
    `RecordingArchiveSettings` (watermarks, age ceilings, confirmed
    `local_only_full_policy`, and confirmed `object_capacity_policy`), plus live
    `RetentionCalculator` usage and What-If projections.
  - Historical block freeze (`freeze_historical/3`), `PD1` rotated-block
    adoption, reservation resolution tracking, transactional `RecordingHold`
    placement/release (`PD5`), append-only `RecordingDisposition` and
    `RecordingAccessAudit` triggers, and audited quarantine / missing-archive
    operator intents.
  - Unified Timeline UI, coverage bucketing, multi-block HLS v7 VOD playlist
    generation, forced-source routing (`auto`, `local`, `archive`), SHA-256
    digest verification, `X-Recording-Copy` headers, and 4-per-session /
    64-per-node read admission.
- **Requires active `core-elx` and `serviceradar-nvr` runtime workers:**
  - **Continuous capture & auto-archive:** Saving a `continuous` policy persists
    the assignment in CNPG immediately; unattended continuous capture and
    background upload retries execute through `ContinuousRecorder` and
    `ArchiveBlockJob` on `core-elx`.
  - **Volume reconciliation & live member sync:** Core reconciles interrupted
    recordings and failed live registrations. Recovered media appears on the
    timeline after cataloging. See
    [Interrupted block recovery](https://github.com/carverauto/serviceradar/blob/staging/docs/nvr-ingest.md#interrupted-block-recovery)
    for eligibility and outcomes. Quarantine of damaged blocks and desired
    budget pushes are pending. See the
    [reconciliation and storage sync tasks](https://github.com/carverauto/serviceradar/blob/staging/openspec/changes/add-nvr-retention-and-timeline-playback/tasks.md).
  - **Background eviction & byte-range media readers:** Automatic local disk
    reclamation runs every 60 seconds per configured NVR member through
    `LocalRetentionJob` on `core-elx`'s `maintenance` Oban queue (enforcing the
    `C1` watermarks and age ceilings with `PD5` hold checks, NVR
    `POST /v1/blocks/<id>/reclaim`, and lookup verification, capped at 500
    blocks per pass while the deployment recovery gate and member inventory are
    ready). See [application-managed object retention](#application-managed-object-retention-and-object-tier-byte-budget).
    `ArchiveRetentionJob` deletes expired archive objects and, with
    `reap_oldest`, the oldest ones when the archive nears its space limit. When
    local reclamation cannot run (for example
    while the recovery gate is closed or `local_only_full_policy` is
    `stop_when_full`), NVR spools retain sealed blocks and refuse new capture
    admission once spool budget is reached. Local timeline
    init/fragment playback uses the opt-in NVR read listener (`nvr.read.enabled`
    in Helm) and `CameraTimelineReader.NVRLocal` (returning `503
    recording_read_unavailable` when the read client is unconfigured or
    unreachable); archive-only playback and local-to-archive fallback use the
    opt-in per-request isolated archive reader (`archiveReader.enabled: true`
    with `archiveReader.mode: perRequest` in Helm, wiring
    `SERVICERADAR_TIMELINE_ARCHIVE_READER_CONFIG` and
    `CameraTimelineReader.Archive`), returning `409
    archive_playback_not_available` when no archive reader is installed.

## Related pages

- [Credential Management: Camera archive storage](./credentials.md#camera-archive-storage)
- [Roles & Permissions: Camera recording and storage settings](./rbac-and-roles.md#camera-recording-and-storage-settings)
- [Object Store Retention (NATS JetStream internal artifacts)](./object-store-retention.md)
- [NVR runtime and replicated storage](https://github.com/carverauto/serviceradar/blob/staging/docs/nvr-runtime.md)

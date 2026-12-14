# Design: recording storage that spans several buckets

## Where a recording is

The recording catalog (`platform.camera_recording_catalog`) is the index. It has
one row per recorded block with the camera, the stream, the time range and the
archive destination (`archive_binding_id`), which names the endpoint, bucket and
prefix. The block's archive receipt lists the exact objects with their sizes and
checksums.

Playback, downloads, holds and deletion all start from that row. A timeline that
crosses a change of bucket reads some blocks from one bucket and some from the
next. No second index is needed, and none is added: two records of where video
is could disagree.

A block is tied to a bucket when it is sealed. A block waiting for upload during
a change of bucket still goes to the bucket it was tied to.

## D1. What counts as one storage

`ArchiveBinding` rows are immutable and carry `provisioning_ref` and
`generation`. Two destinations belong to the same storage when

- they have the same endpoint and bucket (the rule today), or
- they have the same `provisioning_ref` and it was issued by a control plane,
  that is, it does not start with `operator:`.

An operator reference is excluded on purpose. An operator who registers a new
bucket under the same name is usually moving away from the old one, and the
limit they set is for the bucket in use.

This rule exists in three places today: SQL in `ArchiveCapacity`, and Elixir in
`RetentionCalculator` and `StorageUsageReports`. It becomes one function for
loaded rows, `ArchiveBinding.same_storage?/2`, and one SQL fragment in
`ArchiveCapacity` that the other queries share. Tests cover both.

Overwriting already orders candidates by recording time. With the wider set the
oldest video goes first whichever bucket holds it.

## D2. Making a bucket active

`PUT /v1/media/archive-destination` with `{schema_version, binding_id}` under
the existing media credential, and `GET` for the state.

It is refused, with nothing changed, when

- the destination is not registered or is an operator's own;
- the upload, playback or deletion key has not been delivered by the control
  plane;
- no storage plan with recordings enabled is applied;
- an operator's own destination is active. The install's operator chose it;
- another control-plane reference is active. The two would be separate storages,
  and video in the first would drop out of the space limit.

When no destination was active it makes the bucket active and turns cloud upload
on. When another bucket of the same storage was active it only changes the
bucket. When the bucket is already active it changes nothing. So a customer who
turned upload off keeps it off, however often the control plane repeats the
call.

An older generation can be made active again. That is how an emptied bucket is
reused.

**Keys.** There is one key per role for the whole storage, as today. Before a new
bucket is made active the control plane delivers keys that cover all of its
buckets. The product already keeps the previous keys until running uploads and
deletions finish.

Choosing when to move to another bucket is the control plane's job. It knows the
provider's limits. The product only needs the buckets to count together and the
switch to be safe.

## D3. Chart

`webNg.controlPlaneRuntime.entitlements` installs the storage-plan credential
the same way `media` installs the media credential: Secret name and key,
deployment reference, generation, and render failures for a malformed reference,
a malformed generation, a Secret shared with another purpose, or the variables
being set through `extraEnv`. All enabled purposes must carry the same
deployment reference. No field of the plan itself is a chart value.

## D4. Storage checks at scale

Two things stop working with tens of millions of recordings:

- `ArchiveCapacity.usage/2` adds up every archived recording in SQL, on uploads,
  every five minutes for the warnings, and for the storage page.
- `RetentionCalculator`, `RecordingHealth`, `StorageUsageReports` and
  `CameraRecordingPolicies` load every catalog row and every receipt into memory.
  The settings page, the health page, the metrics endpoint and the daily usage
  report all go through them.

**Kept totals.** Two tables, changed by a trigger on the catalog whenever a
recording becomes stored or stops being stored. A trigger, because several
writers change that state and each would have to remember.

| Table | Key | Holds |
| --- | --- | --- |
| `camera_archive_totals` | destination, camera, stream | bytes, objects and copies stored now |
| `camera_archive_hours` | destination, camera, stream, hour | bytes, objects and copies uploaded and removed |

Rates over 24 hours and 7 days, the 30-day chart and the daily report come from
the hours table. Its windows start on the hour. Hours are kept for 40 days.

**Still found by query**, each over a partial index, because they are few:
recordings waiting for upload, on hold, in quarantine, refused by the provider
or missing, and the oldest recording of a stream. What is on a recorder's disk
is added up in SQL over the rows marked present, which the disk size limits.

A receipt keeps its own byte and object count in generated columns, so that no
query has to open its object list.

**Receipts without a catalog entry** count as stored. The daily recount finds
them, because they come from old installs and hardly change.

**Overwriting** reads the oldest candidates in order and stops at the batch
size, over an index on recording time.

**Recount.** A daily job recounts one stream at a time. It locks that stream's
total, so a writer of another stream never waits, adds up the rows and compares.
A difference is corrected, logged and published as an event.

**No row lists.** Nothing that runs on a page load, a metrics scrape or a
schedule may read the catalog or the receipts without a limit. Lists on the
health page show the newest 100 entries and the full count.

This is a separate stage and pull request. It must be released before an install
stores more than about 50 TB. That figure is an estimate; task 5.5 measures it.

## Alternatives

- **Spread uploads over all buckets at once.** Needs a choice for every upload
  and a rule for buckets of different size. It helps only when one bucket's
  request rate is the limit, which one recording every few seconds per camera is
  far from.
- **A storage pool table.** A second grouping beside the provisioning reference,
  which already says the same thing.
- **Copy video to the new bucket.** Costs traffic and time, and gains nothing
  because every recording knows its bucket.

## Risks

- **Wrong grouping deletes video.** If unrelated destinations were counted
  together, overwriting could remove video from the wrong one. The rule needs an
  exact, control-plane-issued reference; tests cover operator references, a
  different reference and the same bucket under two references.
- **A key that does not cover an old bucket.** Playback of older video would
  fail. The control plane delivers keys for all buckets before it switches, and
  failed reads and deletions already raise alerts.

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
them, because they come from old installs and hardly change. They have no camera
and no hourly uploads, so they add to the space used and not to any rate.

**Overwriting** reads the oldest candidates in order and stops at the batch
size, over an index on recording time.

**The upload check** runs for every upload, so it starts with the kept totals
alone. Footage that cannot be overwritten is part of what is stored. It can only
change the answer between high water and the limit, and only there is it looked
up. That search reads each held recording, so it grows with the footage on hold
and not with the footage stored. Each node
remembers it for a minute. The limit itself is always checked against the current
total, so an older figure cannot take an upload past it.

**Recount.** A daily job recounts one stream at a time. One statement reads the
recordings and the kept total at the same moment and adds the difference to the
total. An upload that commits meanwhile is kept, so nothing is locked and no
writer waits. A difference is corrected, logged and published as an event. The
hours are not recounted: they only feed rates and charts, and expire.

**No row lists.** Nothing that runs on a page load, a metrics scrape or a
schedule may read the catalog or the receipts without a limit. Lists on the
health page show the newest 100 entries and the full count. The health page
also stops counting reservations that became a recording, which is nearly all of
them; it counts the ones that did not.

**Measured** on a scratch database with synthetic recordings of 200 cameras over
100 days. 25,000 of them were on hold, or 3,400 in the smallest set. Both
versions gave the same totals. Times are seconds, as seen over a link with a 20
to 30 ms round trip.

| | Before, 100,000 | Before, 5 million | Before, 50 million | After, 50 million |
| --- | --- | --- | --- | --- |
| Upload check | 1.0 | 48 | 1,064 | 0.07 |
| Choosing what to overwrite | 1.6 to 2.7 | 73 | - | 0.1 to 0.5 |
| Usage summary | 15 to 21 | - | - | 2.6 to 3.2 |
| Metrics | 16 to 20 | - | - | 1.2 to 1.6 |
| Health page | 26 to 29 | - | - | 3.0 to 5.5 |
| Storage page | 1.6 | 57 to 61 | - | 1.6 to 1.9 |

The dashes were not measured. The usage summary, the metrics and the health page
loaded every row, and the first and last of them already needed 640 to 860 MB of
memory at 100,000 recordings. The others would have taken too long.

- The trigger adds about 0.3 ms to a state change.
- Between high water and the limit the upload check also looks up the footage on
  hold. That took 1.5 seconds with 10 camera-days on hold (25,000 recordings) and
  10 to 12 seconds with 100. The usage summary, the metrics and the health page
  grow in the same way. Uploads share one such search a
  minute per node.
- The recount took 7 seconds per stream and 75 seconds for receipts without a
  catalog entry.
- The migration took 4 minutes at 5 million rows and blocks uploads meanwhile.

This is a separate stage and pull request. The old upload check passed the
15-second query limit between 100,000 and 5 million recordings. An install has to
have this stage before it gets there.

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

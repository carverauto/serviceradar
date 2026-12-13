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
`RetentionCalculator` and `StorageUsageReports`. It moves to one module that the
three use, so that the limit, the warnings and the report cannot disagree.

Overwriting already orders candidates by recording time. With the wider set the
oldest video goes first whichever bucket holds it.

## D2. Making a bucket active

`PUT /v1/media/archive-destination` with `{schema_version, binding_id}` under
the existing media credential, and `GET` for the state.

It is refused, with nothing changed, when

- the destination is not registered or is an operator's own;
- the upload, playback or deletion key has not been delivered by the control
  plane;
- no storage plan is applied;
- an operator's own destination is active. The install's operator chose it.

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

## D4. Running totals

Usage is added up from the catalog and receipts each time. That is fine for
hundreds of thousands of blocks and not for tens of millions, which is what
several buckets mean.

A table keeps the stored bytes per destination, camera and
stream. It is updated in the same transaction as the catalog's archive state, and
a daily job recounts it and reports any difference. Held video is still found by
query, because a hold covers few blocks and changes without touching the
catalog.

This is a separate stage. It must be released before an install stores more than
about 50 TB, and the rest does not wait for it.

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

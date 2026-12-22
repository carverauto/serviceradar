# Change: Recording storage that spans several buckets and connects itself

## Why

Object storage providers limit how much one bucket can hold. An install that
keeps more video than that needs more than one bucket, and whoever looks at the
recordings or the space limit should not have to know.

Most of what this takes exists. Every recording already keeps a reference to the
bucket it was written to. Two things are missing:

- The space limit, overwriting the oldest video, the forecasts and the usage
  report count only the bucket in use now. After a move to a second bucket the
  first one would no longer count, so the limit would be exceeded and its video
  would never be overwritten.
- On a hosted install the control plane can deliver a bucket, its keys and a
  storage plan, but cannot switch recording storage on or over to a new bucket.
  An operator has to do it in the settings. The chart also has no way to install
  the credential that authenticates a storage plan.

## What Changes

- Buckets delivered by a control plane under one provisioning reference count as
  one storage: limit, oldest-first overwriting, forecasts, warnings, usage
  report and settings page.
- A private route lets the control plane make a delivered bucket the active one.
  The first time, it also turns cloud upload on. It never turns upload back on
  after someone turned it off.
- The chart can install the storage-plan credential.
- The settings page says in plain words that cloud storage is being set up, and
  shows one storage instead of buckets.
- Usage is kept as running totals, so that checks stay fast with tens of
  millions of recordings.

Not changed: an operator's own destinations. They still count per bucket, and
moving to another bucket there is still a choice in the settings.

## Impact

- Affected capability: `camera-recording` (ADDED requirements). Where they
  differ for a control-plane destination, they take precedence over "Object-tier
  capacity budget" in `add-nvr-retention-and-timeline-playback`, which counts
  one bucket.
- Affected code: `ServiceRadar.Camera.ArchiveCapacity`,
  `RetentionCalculator`, `ServiceRadar.Storage.StorageUsageReports`,
  `RecordingArchiveSettings`, the private control-plane listener in web-ng,
  the Recording & Storage settings page and the Helm chart.
- Self-hosted installs see no change.

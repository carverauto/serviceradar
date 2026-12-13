# Change: Set recording retention for groups of cameras

## Why

Archived video has one retention period for the whole installation, and an
override on each recorded stream. Keeping the entrance cameras for 90 days and
the rest for 14 means editing every stream by hand, and again for each camera
added later. Nothing shows which period applies to which camera.

It is also hard to see how much storage a set of cameras needs. The figures
exist inside the space warnings, but not as a number that an operator, a monitor
or a control plane can read before space runs out.

## What Changes

- **Retention rules.** An SRQL query picks a group of cameras and a rule gives
  the group a retention period. Example: `in:cameras tags.zone:entrance`, 90 days.
- The override on a single recorded stream stays and wins over every rule.
- Rules are edited in the recording settings. Before a rule is saved,
  deleted, disabled or reordered, the page shows the cameras it picks, the
  cameras whose period changes and how much video would be deleted, and asks for
  confirmation if any stream gets a shorter period. A rule's query cannot use time filters.
- If a rule yields a shorter period without a settings edit, for example after
  a tag is removed, the product publishes an event and waits 24 hours before
  applying it. Plan limits keep their own effective time.
- `in:cameras` in SRQL shows the retention period of each recorded stream and
  where it comes from. Filters can match the model and tags of its device.
- **Storage needed.** The product reports how much archive space the recorded
  cameras need for their retention periods, and how many hours of video each
  recorder's disk holds. Both are in the settings, the metrics and the storage
  API a control plane reads.

## Impact

- Affected spec: `camera-recording`.
- Affected code: a new rule resource, `CameraRecordingPolicies`,
  `ArchiveRetention`, `ArchiveRates`, the recording settings page, the
  `in:cameras` query, storage gauges and the control-plane storage status.
- The storage estimates depend on planned work in
  `add-multi-bucket-recording-storage` to make storage figures cheap to read.
- Without rules, retention behaves as it does today.
- Retention on the recorders' own disks is not changed.

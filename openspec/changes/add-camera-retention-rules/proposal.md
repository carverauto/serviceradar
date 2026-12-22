# Change: Show the archive space recorded cameras need

The retention rules this change once contained are part of
[add-camera-recording-rules](../add-camera-recording-rules/proposal.md), so that
one list of rules decides both whether a camera is recorded and how long its
video is kept. Only the ID of this change
still mentions them.

## Why

It is hard to see how much storage a set of cameras needs. The figures exist
inside the space warnings, but not as a number that an operator, a monitor or a
control plane can read before space runs out.

## What Changes

- **Storage needed.** The product reports how much archive space the recorded
  cameras need for their retention periods, and how many hours of video each
  recorder's disk holds. Both are in the settings, the metrics and the storage
  API a control plane reads.

## Impact

- Affected spec: `camera-recording`.
- Affected code: `ArchiveRates`, the recording settings page, storage gauges and
  the control-plane storage status.
- The estimates depend on planned work in `add-multi-bucket-recording-storage`
  to make storage figures cheap to read. They do not depend on rules.
- Retention itself is not changed.

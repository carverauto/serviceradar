# Change: Record cameras by rule

## Why

Every camera stream needs its own hand-made recording policy. A camera that
discovery adds is not recorded until someone notices and creates one, and the
camera page only says "No continuous recording policy active". That does not
work for an estate of 8,000 cameras.

The merged but unbuilt change `add-camera-retention-rules` lets an SRQL query
pick cameras and set how long their video is kept. A second list of rules for
whether to record would leave operators with two orderings over the same cameras.

## What Changes

- **Recording rules.** One ordered list. A rule is an SRQL query over
  `in:cameras`, whether to record the cameras it picks, and how: which stream,
  where it is stored, visual indexing and, optionally, how long it is kept.
  Example: `in:cameras tags.zone:entrance`, record the highest stream, 90 days.
- **Order.** A camera's own settings win, then the first rule that picks it.
  A camera that no rule picks is not recorded. Existing hand-made policies
  become the cameras' own settings and keep working unchanged.
- **Recorders are assigned automatically.** Cameras are spread over the
  recorders with free sessions. Every camera that cannot be placed is listed
  with the reason.
- **Preview.** Before a rule is saved, disabled, moved or deleted, the page
  shows which cameras start, stop or change, and the bitrate, storage and
  recorder sessions this needs.
- **Unattended changes are careful.** A new camera starts recording by itself.
  If a tag, group or other inventory change would stop recording, change how a
  camera is recorded or shorten its retention, the product publishes an event
  and waits 24 hours. A failed query changes nothing.
- **No rule ships.** A "Record all cameras" button prepares one and shows what
  it costs before it is saved.
- **Plain wording.** The Recording & Storage pages lose table names, module
  names and task codes, and a camera that is not recorded links to "Create a rule".

## Impact

- Affected spec: `camera-recording` (ADDED requirements).
- **`add-camera-retention-rules` is amended in this change.** Its rules, their
  safety properties and the retention fields in SRQL move here. It keeps only
  "Storage Needed By Recorded Cameras", which the preview here uses once it exists.
- `add-camera-walls-and-dashboard-catalog` task 2.3 provides the `tags.*`,
  `group`, `region` and `model` filters on `in:cameras`. Rules work without them
  on name, vendor, agent, gateway and device, but are of limited use until then.
- `add-scalable-camera-recording-plane` owns recorder pools and handing a camera
  from one recorder to another. This change only picks a recorder for a camera
  that has none, and never moves one by itself.
- Affected code: `ServiceRadar.Camera.CameraRecordingPolicy`,
  `CameraRecordingPolicies`, `ArchiveRetention`, `ArchiveRates`, a new rule
  resource and job, `SRQLInputResolver`, `rust/srql` `camera_sources.rs`, the
  recording settings and camera recording pages, the admin API and the settings
  backup. `ContinuousManager` keeps reading the same policy rows.
- Without rules, recording behaves as it does today.

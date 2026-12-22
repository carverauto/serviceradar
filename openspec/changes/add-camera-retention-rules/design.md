# Design: Archive space needed by recorded cameras

The rules this change once described are now in
[add-camera-recording-rules](../add-camera-recording-rules/design.md). The
retention used below is the effective one, whether it comes from a stream's
override, a rule or the installation's default.

## Storage needed

    needed = (sum over archived streams of (bytes per day x retention days)
              + locked bytes)
             / overwrite threshold

Use the [object-tier capacity budget](../add-nvr-retention-and-timeline-playback/specs/camera-recording/spec.md#requirement-object-tier-capacity-budget)
to identify non-reapable bytes in each bucket. Exclude copies already covered
by the stream estimate. Report the remaining locked bytes separately as well
as including them in the calculation.

Bytes per day are measured where there is enough history. For a new camera
they come from its stream's bitrate, so the figure rises when the camera is
set to record, not weeks later. The overwrite threshold is the installation's
setting for how full the archive gets before the oldest video is overwritten
(`object_high_water_percent`). Without a space limit or an active overwrite
policy, use 90% for planning. Streams without a known bitrate are counted and
named, not guessed. Streams kept without limit have no total; they are
reported as bytes per day.

For each recorder disk the product reports its size, the bytes written per day
and the hours of video that fit.

| Place | Figures |
| --- | --- |
| Storage tab | space needed next to the limit, with the cameras that need most |
| Metrics | needed bytes, locked bytes, unlimited bytes per day, streams without an estimate, and per recorder the hours that fit |
| Control-plane storage status | the same |

The product reports. It does not buy or resize anything.

## Risks

- **Bitrates change.** A new camera's estimate is replaced by its measured rate
  after a day of recording.

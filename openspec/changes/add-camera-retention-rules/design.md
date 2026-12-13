# Design: Retention rules for groups of cameras

## D1. Which period applies

For each recorded stream, the first of these that is set:

1. The override on the stream's recording policy.
2. The first enabled rule, by priority, whose query picks the camera.
3. The installation's default.

A plan maximum then caps the result, as today. A recording on hold is never
deleted, whatever the period.

## D2. The rule

| Field | Meaning |
| --- | --- |
| `name` | unique, shown wherever the rule applies |
| `enabled` | off means the rule picks nothing |
| `priority` | a unique number; the lowest wins |
| `target_query` | SRQL over `in:cameras` |
| `retention_mode`, `retention_days` | `limited` with 1 to 3,650 days, or `unlimited` |

The query goes through the existing `SRQLTargetQuery` checks with `cameras` as
the only entity. A query on the retention fields from D5 is refused, because the
rule would then depend on its own result. A query with a time filter is refused
with a message too: `time:` compares when the camera record was last updated, so
a camera would leave the rule just because time passes.

Queries over `in:devices` were considered. A camera's recording belongs to its
camera record, and one device can have several cameras, so the rule targets
cameras and `in:cameras` gains the device fields people group by.

## D3. The result is stored

Deletion runs every five minutes and cannot be undone. It must not depend on a
query that happens to fail at that moment. So each recording policy stores the
period its rules give it, and the rule it came from.

The stored result is worked out again when a rule changes, when a recording
policy is created, and every five minutes before the deletion job picks its
recordings.

If a rule's query fails, every stream keeps its stored result, and a health
check reports the rule. A failed query never makes a camera fall through to a
shorter period.

## D4. A period that gets shorter by itself

When a person shortens a period, they have seen what will be deleted (D6). A
period can also get shorter without anyone looking: a tag is removed, a camera's
availability status changes or its device is deleted. Whenever the shorter period
does not come from a person's change on the settings page, whatever the cause,
the new period starts after 24 hours, and an event names the camera, the old and
new period and the time it starts. A period that gets longer applies at once.
The wait applies to the period the rules give a stream; a plan maximum is applied
on top and keeps its own effective time, with no extra wait.

## D5. SRQL

`in:cameras` gains, for each recorded stream in `stream_profiles`:

- `retention_days`, empty for unlimited
- `retention_source`: `stream`, `rule` or `default`
- `retention_rule`, the rule's name

`retention_days`, `retention_source` and `retention_rule` are also filters. A
camera matches when one of its recorded streams does, so
`in:cameras retention_rule:"Entrances"` lists a rule's cameras.

New filters from the camera's device: `model` and `tags.<key>`, with the
meaning they have in `in:devices`. A site is a tag there, so no extra field is
needed.

## D6. Settings page

The Retention tab gets a list of rules in priority order. A rule's form has the
query builder other target queries use. Before a rule is saved, deleted, disabled
or moved in the order, the page shows:

- how many cameras it picks, and their names
- the cameras it no longer picks
- how many of them have an own override, which still wins
- the old and new period of every stream whose period changes
- how much video is older than its new period and will be deleted for good
- the archive space needed before and after

When any of these changes deletes video, it needs the same confirmation as
shortening the default period. That includes a stream that falls back to another
rule or to the default. The recording policy of a camera shows the period and its
source.

## D7. Storage needed

    needed = (sum over archived streams of (bytes per day x retention days)
              + locked bytes)
             / overwrite threshold

Locked bytes are stored video that cannot be deleted: video on hold, in
quarantine or refused by the provider that is older than its stream's retention
period, so nothing is counted twice, and all stored video without a catalog
entry, which belongs to no stream; they are also reported as a separate figure.

Bytes per day are measured where there is enough history. For a new camera they
come from its stream's bitrate, so the figure rises when the camera is set to
record, not weeks later. The overwrite threshold is the installation's setting
for how full the archive gets before the oldest video is overwritten
(`object_high_water_percent`). Without a space limit, 90% is used. Streams
without a known bitrate are counted and named, not guessed. Streams kept without
limit have no total; they are reported as bytes per day.

For each recorder disk the product reports its size, the bytes written per day
and the hours of video that fit.

| Place | Figures |
| --- | --- |
| Storage tab | space needed next to the limit, with the cameras that need most |
| Metrics | needed bytes, locked bytes, unlimited bytes per day, streams without an estimate, and per recorder the hours that fit |
| Control-plane storage status | the same |

The product reports. It does not buy or resize anything.

## Risks

- **Two rules pick one camera.** The priority decides, and the page shows which
  rule won.
- **Bitrates change.** A new camera's estimate is replaced by its measured rate
  after a day of recording.

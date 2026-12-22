# Design: Recording rules

## What exists

- `CameraRecordingPolicy` has one row per camera and stream: mode (`off` or
  `continuous`), recorder, storage, retention override, visual indexing and a
  revision. `ContinuousManager` reads the continuous rows every 5 seconds and
  starts, updates or stops recorders to match.
- A recorder accepts 1 to 16 sessions (`nvr.maxSessions`, chart default 1) and
  reports its limit in its status.
- `CameraRecordingPolicies.what_if_preview/2` projects sessions, local window,
  throughput and archive use for one changed policy.
- `SRQLTargetQuery` checks target queries, `SRQLInputResolver` reads a whole
  selection or fails, and credential rules already use priority with the lowest first.

## D1. One list of rules

A retention-only rule and a recording rule would pick the same cameras with the
same queries, in two orders. The operator would have to compare both lists to
learn what happens to a camera. So there is one list, and retention is an
optional field of a rule. `add-camera-retention-rules` is not built yet, so
nothing has to be migrated.

The first matching rule decides everything. Letting each setting fall through to
the next rule that sets it was considered. It saves some repetition, but then
one camera's behaviour comes from several rules and is hard to predict.

## D2. The rule

| Field | Meaning |
| --- | --- |
| `name` | unique, shown wherever the rule applies |
| `enabled` | off means the rule picks nothing |
| `priority` | unique position in the list; the lowest wins |
| `target_query` | SRQL over `in:cameras` (D8) |
| `action` | `record` (continuously) or `do_not_record` |
| `stream` | `highest`, `lowest`, or a stream name |
| `storage` | installation setting (default), local and archive, or local only |
| `visual_index` | off (default) or on, with the existing default limits |
| `retention` | installation setting (default), 1 to 3,650 days, or unlimited |

A `do_not_record` rule has only the first five. Continuous recording is the only
recording mode that exists; schedules or motion can become further actions later.

A rule does not name a recorder. A camera's own settings still can.

**Stream.** Vendors name streams differently, so `highest` and `lowest` compare
the reported picture size, then the reported bitrate. A camera with one usable
stream uses it. A name is compared without regard to case. If no stream has the
name, or several streams report neither size nor bitrate, the camera is listed as
not placed with that reason; no other stream is recorded in its place. UniFi
Protect reports size and bitrate already, the AXIS plugin does not yet.

The chosen stream is kept while the camera still offers it and the rule's choice
is unchanged, so a new firmware's figures do not switch streams.

## D3. Which settings apply

For whether and how a camera is recorded:

1. The camera's own settings. If any stream has them, no rule adds or changes
   recording on that camera.
2. The first enabled rule that picks it.
3. Otherwise it is not recorded.

For how long archived video is kept, per stream:

1. The stream's own retention override.
2. The retention of the first enabled rule that picks the camera, if it sets one.
3. The installation's default.

A camera with its own recording settings and no retention override therefore still
takes its retention from a rule, as the retention change promised. A plan maximum
caps the result. A recording on hold is never deleted.

**A stream that stops being recorded keeps the retention it had**, whether a
rule turned it off, no rule picks it any more or a rule now records another
stream. Turning recording off must not also delete video. Someone who wants it
gone sooner sets an override on the stream.

**No rule ships.** Recording everything costs disk and archive space and may not
be lawful everywhere, so it is a decision for the operator. "Record all cameras"
opens the form with `in:cameras` and the highest stream filled in, and the usual
preview.

## D4. The result is stored in the policy rows

`CameraRecordingPolicy` stays the only thing recording, deletion, timelines and
reports read. It gains:

- `origin`: `own` or `rule`. Every existing row becomes `own`, including rows
  that are off, which keep meaning "do not record".
- `rule_id` of the rule that set it.
- the retention its rule gives it, and that rule's ID, kept apart from the
  stream's own override.

Working out rules at read time was considered. Deletion cannot be undone and must
not depend on a query that fails at that moment, and every reader would need changes.

`policy_revision` rises only when an effective recording setting changes. Rows
written by a rule go through the same actions, limits and change history as
others, with the rule named as the cause.

A second table holds one row per camera that a rule picks: the rule, the state
(recorded, not recorded, waiting) with its reason, and any change waiting under
D7. A camera that cannot be placed needs a home, since a continuous policy
requires a recorder.

An operator can give a camera its own settings, or return it to the rules after
seeing the preview for that camera.

## D5. Recorder assignment

A camera without a recorder goes to the one with the most free sessions: its
reported limit minus the continuous policies assigned to it, including own
settings. Ties go to the lowest assigned bitrate, then the name. A recorder whose
limit is unknown or that does not answer gets no new cameras.

- An assigned camera stays where it is. Moving it interrupts recording, so
  nothing is rebalanced.
- Free sessions go to rules in order, then to cameras by name. A camera that is
  recording never loses its session to an earlier rule.
- The same step applies the plan's camera limit.
- Cameras left over are **waiting**, with a reason: all recorder sessions are
  used, the plan's camera limit, no matching stream, or streams that cannot be
  compared. The settings page shows their number and list, a health check reports
  them, and every pass tries again.
- If a recorder fails or is removed, its cameras are reported and stay assigned
  to it. A person can move them. Automatic takeover needs the fenced handoff in
  `add-scalable-camera-recording-plane`.

Example: a rule picks 300 cameras and two empty recorders accept 16 sessions
each. 32 cameras start, 268 are listed as waiting, and the page says that 17 more
recorders of this size are needed. At 16 sessions, 8,000 cameras need 500
recorders. This change reports that limit; it does not raise it.

## D6. When rules are worked out

One job works out all rules every five minutes, under a transaction lock so that
passes never overlap. It also runs right after a rule or a camera's own settings
change, and at the start of the archive deletion job, so that a longer retention
applies before anything is deleted.

There are no hooks on discovery, tags, groups or lifecycle. They have many
writers and a missed one would go unnoticed. The interval also collects bursts of
changes into one pass. A new camera starts recording within about five minutes.

A pass reads every rule's whole selection. If a query fails, cameras picked by a
rule above it are still handled, and every other camera keeps its stored result.
A camera without one stays undecided, because the failing rule might say not to
record it. A health check names the rule.

Missing cameras are still in `in:cameras`, so they keep their settings and
session. For a removed (retired) camera recording stops at once, as today; the
pass turns its rule-made rows off, which frees the session, and its video keeps
its retention. When it is restored, it is handled like a new camera.

## D7. Changes nobody made on the settings page

| Change | When |
| --- | --- |
| Start recording, longer retention | at once |
| Stop recording | after 24 hours |
| Other stream, storage or visual indexing | after 24 hours |
| Shorter retention | after 24 hours |
| Anything a person confirmed in a preview | at once |
| The recorded stream is no longer offered | at once |
| Plan limits | at their own effective time |

During the wait the camera keeps its stored result. If the rules give the old
result again, the change is dropped, so a camera that briefly leaves a query
notices nothing. If they give a third result, the wait starts again.

When a wait starts, an event names the rule, the cameras, the old and new
settings and the time. Changes from one rule in one pass share an event. The
settings page lists waiting changes with "Apply now" and "Keep as it is", which
makes the current settings the camera's own.

Stopping recording never deletes video and never releases a hold.

## D8. Queries

The query goes through `SRQLTargetQuery` with `cameras` as the only entity. A
rule may filter only on: camera ID, device, name, vendor, vendor camera ID,
agent, gateway, model, region, group and `tags.*`. Everything else is refused
with a message that names the field:

- `time:`, because a camera would leave the rule as time passes
- `sort:`, because the resolver controls the order for paging
- availability, lifecycle, last event and `viewable`, because recording must not
  stop when a camera goes offline
- the recording and retention fields of D10, because the rule would depend on
  its own result

This is a list of allowed fields, so that a field added to `in:cameras` later
does not become usable by accident. The retention change allowed availability;
it is refused here because it would now switch recording.

The job reads all cameras, whatever the author may see. Selections are paged by
camera ID. With today's order by name and offset, a camera added or renamed
between two pages can push another one out of the result, and a camera skipped by
a `do_not_record` rule would start recording.

## D9. Preview

The preview works out the rules as they are and as they would be, for the same
cameras, and shows the difference:

- cameras picked, and of those how many have their own settings or are already
  decided by an earlier rule
- cameras that start, stop or change, and cameras that will wait, with reasons
- added bitrate, archive space per day and in total for the retention, compared
  with the space limit, and when the oldest video would be overwritten
- sessions used and available for each recorder, and how many recorders are missing
- streams whose bitrate is unknown, counted and named
- streams whose retention gets shorter, and how much video will be deleted

It extends the [single-policy preview](../../../docs/docs/camera-recording.md#pre-save-what-if-capacity-and-throughput-preview)
to many cameras. The lists are paged and never cut.

Stopping recording or shortening retention needs an explicit confirmation, even
if no video is due yet. The confirmation covers exactly what was shown: if the
difference has changed by the time of saving, the new preview is shown instead.
Changes already waiting under D7 are not part of the edit and keep their wait.

Too few sessions or too little space does not block saving. The page says so
and the cameras are listed as waiting.

## D10. SRQL

`in:cameras` gains `recording_state` (`recorded`, `waiting`, `off`),
`recording_source` (`camera`, `rule`, `none`) and `recording_rule`, plus
`retention_days`, `retention_source` and `retention_rule` for each recorded
stream. All are filters too: `in:cameras recording_state:waiting`.
`recorded` means that a recorder is assigned. Whether it runs stays in the
recording health.

## D11. Permissions, API and backup

- `settings.recording.view` shows rules and results. Camera names follow the
  viewer's camera access; other cameras are counted.
- Changing or previewing a rule needs `settings.recording.manage` and camera view
  access to the whole installation, because a rule acts on all cameras.
- The admin API offers list, read, create, update, delete, reorder and preview,
  next to the credential rule routes. A write that needs confirmation is refused
  with the preview and a token; the caller repeats it with the token.
- Rules and cameras' own settings are added to the settings backup, and rules
  have change history. Nothing is configured through Helm.

## D12. Wording

The Policy tab becomes **Recording**: the rules, then cameras waiting, waiting
changes, and cameras with their own settings. The installation's default
retention stays on the Retention tab.

All Recording & Storage pages and the camera recording page describe things as an
operator sees them. They do not show table, module, event or setting key names,
permission keys, internal state names or codes from planning documents. IDs an
operator needs for support stay in a details section.

"No continuous recording policy active" becomes "This camera is not being
recorded", with the reason and, for users who may change it, "Create a rule" and
"Record only this camera". The rule form then shows in its preview what happens
to that camera.

## Risks

- **A broad rule fills the archive and old video of other cameras is
  overwritten.** The preview shows when, before saving.
- **A new camera is recorded without anyone deciding that.** That is the purpose
  of a rule. A `do_not_record` rule placed first excludes private areas.
- **A wrong tag change stops many cameras after 24 hours.** The event and the
  list of waiting changes show it, and restoring the tag cancels it.
- **A camera is discovered first and tagged as private later.** It may record
  until the tag is set, and then up to 24 hours more unless someone uses "Apply
  now". Rules for private areas should use something known at discovery, such as
  the name, or the camera should get its own settings.

## Open questions

1. Should a rule ship and be on? Recommended: no, only the one-step setup.
2. Is 24 hours right for stopping recording? Recommended: yes, the same as for
   retention, so there is one number to remember.
3. Should a rule record two streams, for example the high one for 7 days and the
   low one for 90? Recommended: not now. Own settings can do it per camera.
4. Should a rule limit which recorders it may use, for example by site?
   Recommended: wait for recorder pools and add the pool to the rule then.
5. Should cameras of a failed recorder move by themselves? Recommended: not
   before the fenced handoff exists; report them and let a person move them.
6. Should `highest` be the stream filled in for "Record all cameras"?
   Recommended: yes. Evidence quality is the usual reason to record, and the
   preview shows the cost of both choices.
7. Should a tag that brings a camera under a `do_not_record` rule stop recording
   at once? Recommended: no, keep one behaviour with "Apply now", since a wrong
   tag on a group would otherwise stop many cameras immediately.

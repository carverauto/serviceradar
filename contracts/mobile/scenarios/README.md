# Shared scenarios

Each file says what the apps do for given server answers. `mobile/features.json` names the files of
each feature, and an app plays those of every feature in its `Feature` enum, released or not. The
runners are `mobile/ios/appmodel/Tests/Parity` and `mobile/android/appmodel/tests/parity`. An unknown
word fails the test, and so does a file that no feature names. The last step is an `expect`.

- `about`: what the scenario protects.
- `after`: a scenario to play first, optional.
- `steps`: played in order. A step has one of these:
  - `answers`: the server's answer for each request (`"POST /oauth/token"`), kept until it is
    replaced. All queries have one path, so the name of a request may end with what the query
    searches (`"POST /api/query in:alerts"`), which goes before the name without it. It may also end
    with the whole text of a query, which goes before both.
    One of `file` (in `contracts/mobile/`), `json`, `text` or `failure` (`offline`,
    `untrusted_certificate`), or `base64` (a picture), and `status` when it is not 200, and `headers`.
    With `leave`, the user leaves the app for so many seconds before the answer arrives. With `hold`,
    the answer waits for an `answer` step.
  - `do`: what the user does, with its parameters: `start`, `restart`, `connect` (`address`),
    `sign_in` (`browser`: `approve`, `refuse`, `close`), `retry`, `refresh` (the app comes back to
    the front), `open_folder` (`folder`), `load_more`, `open_dashboard` (`dashboard`, `folder`),
    `set_variable` (`name`, `value`), `sign_out`, `lock_after` (`seconds`, null for off), `leave`
    (`seconds` until the app comes back to the front), `unlock`. A `sign_in` with `seconds` takes that
    long in the browser. The user knows the passcode of the device. On the screen of the tab that is
    shown, which is `home` at first: `open_tab` (`tab`), `open_list` (`list`, as the menu of Observe or
    the bell of Home does), `search` (`text`), `choose` (`group`, `choice`), `edit_query` (`text`: open the
    editor from the list, replace the text, run it), `pull` (to refresh), `open_row` (`index`),
    `open_link` (`type`, `id`, `title`, as a row of a map does), `alert_action` (`action`,
    `duration`), `save_query` (`name`: save the query of the list), `open_saved_query` (`name`).
    `load_more` is for this screen when no folder is open. All sections of a device are seen as
    soon as it opens. The next step starts when the app is at rest, which a locked app is.
  - `expect`: what the app then shows. Only the keys that are named are compared: `screen`,
    `address`, `problem`, `notice`, `installations`, `signed_in`, `pages`, `more`, `variables`,
    `panels`, `locked`, and `sent`, the requests since the `expect` before, in any order. Of a query,
    `sent` has the `text`, and the `cursor` when there is one. Of the screen that is shown: `menu` (the
    entries of Observe, with the reason behind those that are closed), `query` (the text), `custom`
    (whether the chips cannot say it), `rows` (their titles), `more`, `title` (of a device or an
    alert), `sections` (`shown`, `empty` or `failed`), `actions` (the buttons of an alert) and
    `message` (what stands in place of the rows, or what came of the last action on the alert).
    `saved_queries` has the names of the user's queries.

## Home and alerts

The words of the scenarios `home_*` and `alert*_*`. The phone has English texts, the 24-hour clock and GMT. The
clock of the phone starts at 2026-06-12T12:00:00Z, and only `wait` and `leave` move it.

- `do`:
  - `open_tab` has the tabs `home`, `alerts`, `devices`, `cameras` and `explore`. `observe` and `dashboards` of
    the older scenarios open Explore.
  - `see_home`: the user opens Home and sees all of it. In a scenario without this step the app is not asked for
    the state of the installation.
  - `press` (`button`): a button of the state field, of the red band, of the undo strip or of a question. A button
    that is off does nothing.
  - `open_segment` (`segment`: `Open`, `Snoozed`, `Resolved`) on the tab Alerts.
  - `open_alert` (`title`): the user opens this alert from Home, also from its last 12 hours, or from Alerts, and
    sees its whole page. After
    `open_row` only the top of the page is seen, for which the app asks for nothing but the alert.
  - `answer` (`request`) has the name that the held answer has in `answers`.
- `expect`:
  - `tabs`: the titles of the tabs. `badge`: the text on Alerts, or null. `red_bar`: its alert, or null.
  - `field`: the state field with `state` (`critical`, `acknowledged`, `fault`, `unknown`, `calm`, `old`,
    `loading`, `empty`, `cameras`), `title`, `detail` and `buttons`.
  - `failure`: the order of failure. A line has a `name` and a `count`, `of` when the whole is known, `starts`
    when the times are known, and `first` for the first check. `others`: the outages that the sentence leaves out.
  - `last_hours`: `time`, `title` and `detail` of each line, the newest first. Null when the server did not answer.
  - `devices_by_type`: `name` and `count` of each line.
  - `segments`, `counts`, `band`, `groups` and `more` of the tab Alerts.
  - Of an alert: `title`, `detail`, `from` (where the time axis starts), `lanes` (with the `value` at the right
    end), `device`, `site`, `others` (other alerts), `logs`, `history`, `actions`, `message` and `confirm` (the
    open question). What has no data is null or an empty list, and the page has no place for it.

What the scenarios fix:

- **Requests.** The texts are the entries `home_*`, `alert_*` and `alerts_*` of `state_queries.json`. Home needs
  three: the devices by availability, the open alerts and the alerts of the last 24 hours. When a device is offline,
  or when the devices could not be counted, it asks for the offline devices by site. When somebody has to take
  critical alerts or has taken them, it asks for the devices of those alerts, the ones that nobody took first: at most
  ten, those of the oldest alerts, in the order of the list. Then it asks for the offline devices of the one site that
  the sentence names, or for their types when there are more than 24, and for the size of the sites that it names.
  Without a critical alert the site is not a filter, and the size is not asked for. When no device is offline and no
  critical alert is open it asks for the devices by type. The red bar, the badge, Home and Alerts share one answer. It
  is asked for again after 60 seconds while the app is in front, on a pull, and after the app comes back to the front
  when it is older than that. On the tabs that show only the badge and the red bar, the app asks for the open alerts
  and nothing else. No request loads all devices or all alerts.
- **A part that fails.** A round fails when the open alerts do not come, or without the right to them the number of
  devices. Every other part that the server does not answer is left out, whatever the reason, and the rest is shown.
  Without the number of devices nothing is said about the devices that no critical alert is about.
- **State field.** The first rule that is true wins:
  1. `old` when the last round failed or its answer is older than 10 minutes. Red and green are for a state that
     is known. Without any answer before, there is only "No connection". The connection is lost since the last
     answer to a round of Home, of Alerts or of the badge. When that is a later minute than the one of the state, the
     detail begins with the time of the state. All of the old state is in past words, and its lengths end at its time.
  2. `cameras` without the rights to devices and to alerts. `loading` before the first answer. `empty` without
     devices.
  3. `critical` when somebody has to take a critical or emergency alert: it is not acknowledged and not snoozed.
  4. `acknowledged` when all open critical alerts are acknowledged or snoozed.
  5. `unknown` when the devices could not be counted.
  6. `fault` when a device is offline or another alert is open. While only one of several open alerts is not
     acknowledged, and no device is offline, the button is "Acknowledge 1 alert".
  7. `unknown` when a device is unknown, or without the right to devices or to alerts. It says first what is
     unknown. Its field is neither red, nor amber, nor green.
  8. `calm`: all devices are online and no alert is open.
- **Sentence.** A critical alert about an offline device speaks for the site of the device. One site is named, several
  are counted, and one device has its own name. Sites that no critical alert is about are `others`. Without site names
  no place is named, and the first devices are. A critical alert without an offline device has its own title. Several
  alerts are counted as "critical alerts", because the badge counts all others too. "Since" is
  `availability_changed_at` of the device that stopped first, never `last_seen_time`, which other sources also move.
  Devices that are offline for a day or longer are not counted in the sentence when newer ones are there and all of
  them are known. They are one line of `others`.
- **Many critical alerts.** When they are about more than ten devices, or their list goes on after its first page, the
  sentence is about all offline devices and names no first device. Then the time of the oldest alert stands there, but
  not when the list goes on, because the older ones are missing. A list of critical alerts goes on when there is a
  next page and the last row of this one is critical and not acknowledged. No number is exact then: "More than 100
  critical alerts are not acknowledged.", and the button is "Acknowledge these 100". After such an acknowledgement the
  app asks for Home again.
- **Order of failure.** Devices that stopped in the first minute have a line each. The later ones are grouped by
  their type, in the order of their first minute, and a group of one has its name. Types without a word of their
  own are "devices". With more than 24 devices the server counts them by type, and no times are given. Several
  sites have a line each, with the time when a critical alert is about a device there. The five that stopped
  first have a line, and one more counts the others: "2 more sites".
- **Devices by type.** The largest first. Types without a word of their own are together in "Other devices", which is
  the last line. Without any other type there is no such part.
- **Badge.** Open alerts that nobody acknowledged, without the snoozed ones. While the list goes on after its
  first page it has a "+", and above 99 it is "99+".
- **Last 12 hours.** An alert that is over stands where it ended, an open one where it was raised, and an
  acknowledgement of the user stands for itself. The list ends after 12 lines, with a way to all alerts. Without a
  line the text is "No alert was raised in the last 12 hours.", and without an answer "The last hours could not be
  loaded."
- **Acknowledge.** The answer of the server changes all screens at once, without another round. Several alerts
  wait 5 seconds for Undo and are then sent one by one, because the server takes no acknowledgement back.
  A button for several alerts is off meanwhile. Leaving the app sends them at once. So does signing out or removing the
  installation, and the session ends after their answers.
- **Alerts.** The red band has at most three alerts, the oldest first. With more than one, its button is for all
  critical alerts that nobody acknowledged, also for those that have no place in the band: "Acknowledge all 6". Each
  alert opens its page. The further ones head the group "Also not acknowledged". With one page the app counts by
  itself. With more, the counts are those of the server, which has the snoozed ones among them, and Snoozed has no
  number. The segment Snoozed is missing when there are rows and none has the field `snooze_until`: a server without
  it cannot say what is snoozed.
- **Alert page.** The axis starts 30 minutes before the alert was raised and ends now, or 15 minutes after it was
  resolved. A value is averaged over 1 minute up to 3 hours, 5 minutes up to 12 hours, 15 minutes up to 2 days, 1 hour
  up to 14 days and 6 hours beyond. An answer with a next page has not the newest points, so its lane is left out. Of
  several series of reply times the first name of the query counts. A last point that is more than three steps before
  the end of the axis has its time: "3 ms at 11:18". A device that is offline has no reply time: "None for 17 min", or
  "None" without its time. The errors in the logs are counted only when all lines of the time are there, from the
  minute in which the device stopped, or in which the alert was raised when its device is online. Without a line there
  is no lane. The page of an alert that is over says nothing about what is offline now, and the app does not ask for
  the site. Resolve asks first while the device is offline, and while the app does not know whether it is.
- **Lists.** Devices that are offline come first, then the unknown ones, then the others by name. A device or a camera
  is Online, Offline or Unknown. For a camera, "Not online" is the choice of all that are not online.
  The severity of a log is written as a word: Error, Warning, Info. A name of a person in a row stands without the
  server of the address. A limit stands in a row only with its unit, and a message that begins as the title does not
  stand there.

## Cameras

The words of the camera scenarios. The runner has its own clock, a stand-in for WebRTC and one for the
player. Its random source gives every pause a spread of zero. An app is at rest when it waits only for time,
for a held answer, or for the picture.

- `do`:
  - `wait` (`seconds`): the app stays open while the time passes. A step takes no time otherwise.
  - `answer` (`request`): the oldest held answer to this request arrives.
  - `see_tiles` (`indexes`): the rows of the list whose tiles are in sight from now on. None is in
    sight again when the list has loaded other rows.
  - `go_back`, `retry` (Try again, on the screen of a camera), and `open_section_row` (`section`, `index`)
    on the screen of a device.
  - `first_frame`: the picture arrives. `connection_fails`: WebRTC reports it. `network_change`
    (`metered`): the phone changes to another network, or has one again. `picture_in_picture` (`active`).
    `leave` puts the app in the background, as for the lock.
  - `open_recordings`: the user goes to the Recordings part, on a day (`day`) in the time zone of the
    phone (`zone`). `jump_to` (`time`), `step` (`to`: `next` or `previous` recorded part), `play`,
    `pause`. `scrub` (`time`, null when the finger is lifted): the finger is on the timeline. `play_for`
    (`seconds`): so much is played. `player_fails` (`status`): the server refuses the media with this
    status.
- `expect`:
  - `title`, `message` and `actions` are also those of a camera. `parts` are the parts of its screen.
  - `live`: `Connecting`, `Live`, `Reconnecting`, `Ended`, `Off` when the installation has no live view,
    or null without the permission for it.
  - `stills`: of each tile in sight, or of the camera that is open, `captured_at`, or `message` when
    there is none. A tile that waits for its first answer is not listed. An open camera has none while
    its picture is shown.
  - `recorded`: the recorded parts of the day, as times of the day. `player`: `state` (`paused`,
    `playing`, `gap` when nothing was recorded there, `failed`), `at`, and `next`, the recorded time that
    is offered in a gap. `thumbnail`: what stands under the finger: `picture`, a sentence, or null.
  - `sent`: a request that an app repeats while it waits is listed once. That is each `GET` below
    `/api/camera-relay-sessions/` and the `POST` to `webrtc/session`. An app repeats them at least every 2
    seconds, unless the server asks for a longer pause. All other requests are listed each time.

The phone has a picture of 1280 by 720 pixels for a camera, and 640 by 360 on a metered network. The
stand-in for WebRTC answers every offer with the same SDP and finds one candidate, both as in
`camera_live.json`. It opens no connection.

What the scenarios fix, beyond the contract of the server:

- At most four live pictures are open at once, because a phone decodes no more. The next one stays at `Connecting`
  until there is room.
- To reconnect, it closes the viewer session and then the relay, waits, and opens new ones. The server
  gives the same relay again as long as it is open, and keeps it open while it has a viewer.
- A live view that lost its connection tries again after 1, 2, 4, 8, 16 and then every 30 seconds, as long as its
  screen is open. Each pause is longer or shorter by a random part of up to 30 percent, so that many phones do not
  come back in the same moment. The pauses start from 1 second again after 30 seconds of picture.
- While it waits for the next try, the user can tap Try again. This tap or a `network_change` starts the try at once,
  also when the server asked for a pause, and the pauses start from 1 second again. Live view stays at `Reconnecting`.
- A try to reconnect that fails is followed by the next one, also when the relay was not ready after 30 seconds. Only
  403, a 404 to the request that opens the relay, and the refusals with 409 or 422 below end it.
- What an app repeats while it waits for the relay, for the viewer session or for more candidates comes after 0.5
  seconds, then after 1 second, and then every 2 seconds. Each of the three starts at 0.5 seconds.
- After 429 or 503 the app waits for `Retry-After`, or for its own pause when that is longer. This counts for all it
  repeats and for a try to reconnect, also when the pause goes on after the try before has ended. A random part makes
  `Retry-After` only longer, and only before a try to reconnect. The 30 seconds for the relay go on meanwhile.
- After the background, live view opens again without a tap.
- On sign-out, the sessions are closed before the tokens are revoked.
- A close that fails is tried once more, at once.
- A list of recordings is asked for with the times of the local day. A window starts at the position and
  ends with the recorded part, or after 10 minutes. The next one is asked for in the last 60 seconds. It
  names the stream profile of the block that is played.
- A user without the permission for live view gets no stills either, so the app does not ask. The screen
  of a camera opens with the recordings then.
- 429 and 503 do not say that there is no still or thumbnail. A still is asked for again after `Retry-After`, and at
  least after 5 seconds, or after a minute without the header. Thumbnails all wait for `Retry-After`, or 5 seconds
  without it, and then the one under the finger is loaded. Any other answer without a thumbnail is remembered. A
  still that is there stays.
- A still in sight is asked for again after a minute, also on the screen of a camera without a live picture.
- The camera list is searched by "Camera name". The choices of its availability are Online, Not online,
  Degraded and Missing. Online is each of `available`, `online`, `active` and `healthy`, exactly as written, and
  Not online is everything else, also Degraded, Missing and a camera without a status. A row with `unavailable` or
  `offline` has the word Offline, one without a status has Unknown, and one with another text has this text.
- Home of a user who sees neither devices nor alerts counts the cameras of its list: "2 of 14 cameras are offline", or
  "are not online" when one of them has another word than Offline. "All 14 cameras are online" otherwise. While the
  list goes on, it is about "the first 50 cameras".
  "The first" are as many as are loaded, and those that are not online stand first on their page.
- Home without any device says how to get one, under "Ways to add devices", with the same words in both apps: "Install
  an agent", "Connect a controller" and "Add cameras". The user does it in the browser.

Why there is no still, by the `reason` of the server:

| `reason` | Sentence |
| --- | --- |
| `pending` | No picture yet. The camera was asked for one. |
| `agent_offline` | No picture. The agent of this camera is offline. |
| `agent_upgrade_required` | No picture. The agent of this camera needs an update. |
| `authentication_failed` | No picture. The camera refused the sign-in of its agent. |
| `camera_missing` | No picture. The camera is no longer found. |
| `snapshot_unsupported` | No picture. This camera has no stills. |
| 429 or 503, whatever its `reason` | No picture. The server is busy. |
| any other, or another error | No picture. The camera did not give one. |

A thumbnail of a busy server has the sentence "The server is busy."

Why live view has ended:

| Cause | Sentence |
| --- | --- |
| `agent_offline`, whatever its `message` | The agent of this camera is offline. |
| The server refuses with 409 or 422, and has another `message` | That message |
| 403, or 404 to the request that opens the relay | The camera could not be opened. |
| The relay is not ready after 30 seconds, and it is no try to reconnect | The camera did not answer in time. |
| Anything else before there was a connection | The camera could not be opened. |

The browser gives out `code-1`, `code-2` and so on. All values are invented.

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
    searches (`"POST /api/query in:alerts"`), which goes before the name without it.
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
- The camera list is searched by "Camera name". The choices of its availability are Available, Unavailable,
  Degraded and Missing. Available is each of `available`, `online`, `active` and `healthy`, exactly as written, and
  Unavailable is everything else, also Degraded, Missing and a camera without a status. A row without a status has
  the word Unknown, and one with another text has this text.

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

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
    `untrusted_certificate`, `given_up`: no answer comes, and the app has to give the request up itself), and
    `status` when it is not 200. With `leave`, the user leaves the app for so many seconds before the answer
    arrives.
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

The browser gives out `code-1`, `code-2` and so on. All values are invented.

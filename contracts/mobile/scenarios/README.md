# Shared scenarios

Each file says what the apps do for given server answers. `mobile/features.json` names the files of
each feature, and an app plays those of every feature in its `Feature` enum, released or not. The
runners are `mobile/ios/appmodel/Tests/Parity` and `mobile/android/appmodel/tests/parity`. An unknown
word fails the test, and so does a file that no feature names. The last step is an `expect`.

- `about`: what the scenario protects.
- `after`: a scenario to play first, optional.
- `steps`: played in order. A step has one of these:
  - `answers`: the server's answer for each request (`"POST /oauth/token"`), kept until it is
    replaced. One of `file` (in `contracts/mobile/`), `json`, `text` or `failure` (`offline`,
    `untrusted_certificate`), and `status` when it is not 200.
  - `do`: what the user does, with its parameters: `start`, `restart`, `connect` (`address`),
    `sign_in` (`browser`: `approve`, `refuse`, `close`), `retry`, `refresh` (the app comes back to
    the front), `open_folder` (`folder`), `load_more`, `open_dashboard` (`dashboard`, `folder`),
    `set_variable` (`name`, `value`). The next step starts when the app is at rest.
  - `expect`: what the app then shows. Only the keys that are named are compared: `screen`,
    `address`, `problem`, `notice`, `installations`, `signed_in`, `pages`, `more`, `variables`,
    `panels`, and `sent`, the requests since the `expect` before, in any order.

The browser gives out `code-1`, `code-2` and so on. All values are invented.

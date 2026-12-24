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
    editor from the list, replace the text, run it; without `text` the query of the list is run as it is),
    `pull` (to refresh), `open_row` (`index`),
    `open_link` (`type`, `id`, `title`, as a row of a map does), `alert_action` (`action`,
    `duration`), `save_query` (`name`: save the query of the list), `open_saved_query` (`name`).
    `load_more` is for this screen when no folder is open. All sections of a device are seen as
    soon as it opens. The next step starts when the app is at rest, which a locked app is.
  - `expect`: what the app then shows. Only the keys that are named are compared: `screen`,
    `address`, `problem`, `notice`, `installations`, `signed_in`, `pages`, `more`, `variables`,
    `panels`, `locked`, and `sent`, the requests since the `expect` before, in any order. Of a query,
    `sent` has the `text`, and the `cursor` when there is one. Of the screen that is shown: `menu` (the
    entries of Observe), `query` (the text), `custom`
    (whether the chips cannot say it), `rows` (their titles), `more`, `title` (of a device or an
    alert), `sections` (of a device), `actions` (the buttons of an alert), `severities` (the word of each
    row of the logs) and `message` (what stands in place of the rows, or what came of the last action on the alert).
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
  is Online, Offline or Unknown. For a camera, "Not online" is the choice of all that are not online. The severity of
  a log is one word. Its text counts, without white space, the prefix `SEVERITY_NUMBER_` and the digits at its end:
  `warn` is Warning, `err` is Error, and every other text is written with a capital. Without a text its number counts:
  1 to 8 Debug, 9 to 12 Info, 13 to 16 Warning, 17 to 20 Error, 21 to 24 Fatal, and Unknown otherwise. A name of a
  person in a row stands without the server of the address. A limit stands in a row only with its unit, and a message
  that begins as the title does not stand there. A name that is too long loses its middle, and no line breaks inside a
  word.
- **Errors in the logs.** The full height of the lane stands for at least 5 errors in a minute, so that a single error
  is a small bar.
- **Limit.** A value that is above its limit from the first measurement of the axis on is above it "since 07:15 or
  longer".
- **Flows.** The menu has no Flows when the installation keeps none, and when the user may not see them. No text names
  a product behind it. When the server refuses the flows later with `starrocks_required`, the message is "This
  installation keeps no flows." For any other query it is "This installation does not keep this data."
- **No open alerts.** Alerts says "No open alerts" once. "Last resolved" has a place below it only when there is one.

## Devices

The words of the scenarios `device_*` and `devices_*`. Phone, texts and clock are those of Home and alerts.

- `do`:
  - `open_segment` (`segment`: `Online`, `Offline`, `All`) and `choose_site` (`site`, null for all) on the tab Devices.
  - On the page of a device: `open_ports` (the list of its ports), `choose_measure` (`measure`), `choose_range`
    (`range`: `1 hour`, `6 hours`, `24 hours`, `7 days`, `30 days`), `choose_moment` (`time`: the finger is there on the
    time axis). `alert_action` is for the alert of the answer bar.
  - `open_faults`, the line about the faults of the ports, opens the same list. There: `open_segment` (`segment`: `Up`,
    `Down`, `All`), `load_more` and `retry` (Try again).
  - `open_port` (`port`: its name), one of the rows of ports on the page of a device or in the list. On the page of the
    port:
    `choose_direction` (`direction`: `In`, `Out`), `choose_range`, `choose_moment`, `retry` (Try again) and `pull`.
- `expect` on the tab Devices:
  - `sites`: `name` and `text` of each site, and `more_sites`, the line below them, or null.
  - `segments` with their numbers, and `segment`, the one that is shown. Empty and null when there is nothing to choose.
  - `groups`: `title`, or null when the segment says it all, and `rows`, each with `name`, `detail` (below the name),
    `value` (at the right) and `below` (below the value).
  - `rows_failure`: why the last answer failed, when what was here before stays. Null otherwise. Cameras has it too.
- `expect` on the page of a device:
  - `sentence`, `place`, `note`: the texts at its top.
  - `last_reply`, `site` and `logs` (the texts of the lines) of a device that is offline. `alerts`: the titles, and
    `actions`: the buttons of the answer bar.
  - `availability`: `title`, `detail`, and the `parts` of the time axis with `state`, `from` and `to`. Or null.
  - `ports`: `title`, `drawn` (how many are drawn), `state` ("As of 11:42"), or null. `port_rows`: the names
    of the ports with a row there. `faults`: the text of the line about the faults, or null. `ports_note`: what is not
    known about the ports, or null.
  - After `open_ports` or `open_faults`: `title`, `state` (the line below it), `segments`, `segment` (the chosen one),
    `groups` (as on the tab Devices, with the title null for a list that is not in parts), `message` (what stands in
    place of the ports, or why they did not come), `note` (what the server cannot find) and `more`.
  - `measures`: the names to choose from. `measure`: the chosen one with `name`, `range`, `at` and `value`. The last two
    are null when there is no measurement at this moment.
  - On the page of a port: `title`, `state`, `age` ("As of 11:42", or null) and `alias`. `traffic`: `direction`,
    `range`, `value`, `moment` (the text of the time beside the value), `message` (the sentence in place of the value)
    and `failure` (why the last answer failed), each null when it is not there. Null as a whole without traffic.
  - `sections`: the parts that have a place on the page, by the names `Last reply`, `Availability`, `Logs`, `Alerts`,
    `Ports`, `Measures` and `Cameras`, with `shown` or `failed`. The facts and the links to the lists always have one.
  - `parts`: the same names in the order of the page, with `Related` (the links to the lists) and `Facts`.

What the scenarios fix:

- **Requests.** The texts are the entries of `page_queries.json` with the names `devices_*`, `device_*` and `ports_*`,
  and the older ones in `queries.json`. The tab needs two: the devices counted by site and state, and one page of the
  list that is shown. Another segment or another site asks only for its list. A pull and a minute in front ask for
  both again. When more than one page is there, the minute asks only for the counts, because the user would lose their
  place. No request loads all devices, and none is for a single row.
- **A later answer that fails** takes nothing away: the numbers, the sites, the segments and the rows stay. Above them
  stands why, and when the last good answers came: "host01.example.com cannot be reached. Check your connection, then
  try again. This is from 11:58." The same is true of Cameras.
- **No devices.** "No devices yet. Open host01.example.com on a computer to add the first ones.", with the ways to add
  devices of Home. There is no search and no filter then.
- **Numbers.** The segments, the sites and "of 1,940" are the sums of the counts. When 500 groups come, the last ones
  may be missing: the segments then have the numbers of `home_devices`, and a site has "312 offline" without a whole.
  When the counts never came, or the answer has no counts in it, there are no sites, and the segments have no numbers.
- **Sites.** Those with offline devices first, the most of them first, then by all devices, the largest first, then by
  name. A site is not in trouble because nobody knows about some of its devices. The text is "12 of 31 offline", else
  "2 of 27 unknown", else the number of devices. A site with more than 40 devices is one bar with shares instead of a
  tick for each device. At most 12 stand there. Below them is
  "128 more sites, all online", or "5 more sites" when not all of their devices are, which opens all of them. The server
  calls a missing site `Unknown`: that one is "Without a site", stands last and cannot be chosen, because no query
  finds its devices. When it is the only one there is no such part.
- **Segments.** Online, Offline and All, in this order, also when one has no devices. There is no control while the
  devices are not counted yet, when there are none, and when the user may not see them, also not while an answer is
  awaited. The first counts say what the tab begins with: Online, without a device that is online Offline, and without
  either All. That segment, or the one that the user chose, stays while the app runs, also for another site and when
  devices come back online. Only a segment that has become empty makes way for the one that the tab would begin with.
  One that was empty when the user chose it says "No device is offline." or "No device is online at Porto." Without a number nobody knows whether a segment is empty: a site of which the server may have more devices has
  none for All, and none in place of 0.
- **Order.** Online and All are in the order of the server: by hostname, then the devices without one by their address,
  then by ID, so that no page repeats or misses a device. The collation of its database decides about capitals: with
  `C` all names that begin with one stand before the others. Of the offline ones those that failed first stand first, then
  by name, when all of them are there. A longer list keeps the order of the server, which has the newest first. A search
  and a filter keep theirs: offline, unknown, online, each by name.
- **Groups.** A segment is one list, also All. It has a title only for a site: "Offline at Porto" or "All devices at
  Porto". Its rows do not name the site again. A search and a filter have the groups Offline, Unknown and Online.
- **Row.** An offline device has "17 min" and "since 11:43", or "since 10 Jun" when it was not today. An unknown one has
  "Unknown" and "for 14 h", and one that is online "Online" and "for 44 days". In All an offline one has "Offline" and
  "for 17 min", and every row has the sign of its state, too. Without the time of the change only the word stands
  there. A row has no measurement, because no single request has those of 50 devices.
- **Name.** The name when the hostname is this name with a domain behind it: `core-sw-01`, and not
  `core-sw-01.example.com`. The hostname otherwise, then the name, the address and the ID. The title of the page is the
  whole hostname.
- **Search and filter.** With one of them the list is that of `queries.json`, for all sites, without sites and segments.
- **Sentence of a device.** The word for its state and the time since `availability_changed_at`: "Offline for 17 min".
  Only the word when this time is not known. The place is its type and its site. The note says that the device was
  deleted or is out of service. When its state is unknown, without the time of the change, and the page has nothing
  else, the note is "No measurements in the last 24 hours." It stands there only when the server answered both
  questions about the measurements, and had none: not for a user who may not see them, and not after a refusal.
- **Parts of the page.** A part without data has no place on the page, and neither has one that the user may not see.
  One that fails has a sentence and a way to load it again. No part says that there is nothing. Two columns on a wide
  page keep the order.
  - Online: Alerts, Availability, Ports, Measures, Cameras, Related, Facts.
  - Offline: Last reply, Availability, Logs, Alerts, Measures, Ports, Cameras, Related, Facts.
  - The headings are "Last log lines", "Alerts", "Cameras", "Related" and "Facts", and otherwise the
    titles below. No heading has the number of the alerts, because the app asks for ten at most. The facts have "Copy
    all".
- **Offline device.** The app asks for the replies and the last five lines from 30 minutes before the change to 30
  minutes after it, or to now. After a change more than 7 days ago it asks for neither. The last measurement of the
  replies is "Last reply at 11:42". Their unit is a minute, so nothing finer is said. It can be later than the change,
  and the time without a reply begins with it. "All lines" opens the lines of the same time. The app asks for the site,
  too:
  "12 of 31 devices are offline at Porto". What is behind the device is not known. It does not ask what the ports
  carry now.
- **Answer bar.** It is about the most severe alert that nobody acknowledged, the oldest of several, else about the most
  severe one. The answer of the server changes all screens at once.
- **Availability.** The last 7 days until now, because the server keeps the changes for 14 days. The state of the
  device counts since `availability_changed_at`. Each change before it closes the time from `from_since` to
  `changed_at`, in the state `from_state`. All other time is unknown: without `from_since`, between two changes that
  do not touch, and before the oldest one. The percentage is the time online of the time that is known, cut after one
  decimal, and 100 only without an outage. With a minute or more of unknown time the title names the time that is
  known: "98.8% online in the known 2 days 23 h", and otherwise "99.8% online in 7 days". Below it: "1 outage, unknown for 4
  days". When all of it is unknown there is no such part. When the list of changes goes on, all before its last one is
  unknown.
- **Ports.** Those that nobody expects to be up are no fault. The first rule that is true wins:
  1. Switched off: `if_admin_status` is 2.
  2. Down: `if_oper_status` is 2, and the port has an `if_alias` or is a favourite. Without either it has "No link".
  3. Unknown: `if_oper_status` is neither 1 nor 2.
  4. Up, errors in the last hour: one of its rates in the answer is above 0, not only the newest. The rate is no number
     of errors, so none is named. `in_errors` and `out_errors` count since the start of the device and are not used.
  5. Up.
  The load is the larger of the two directions in the newest answer, divided by the speed, as whole percent, "under 1%"
  below that. Without a speed there is only the rate. No port has a load or a rate when one of the two questions about
  the directions was not answered.
- **List of the ports.** It has the choices Up, Down and All, always all three, each with its number. Up has every port
  with a link, also one with errors, and Down every other one. The user came to look at a port that works, so the list
  opens on Up, and on Down only when none is up. It opens on Up also when the device has more ports than the app knows,
  because one of the others can be up. The line about the faults opens the choice that has them: Down when a port is
  down, and otherwise Up. Down has the groups Down, No link, Switched off and Unknown, each with its number, so that
  nobody takes an unused port for a fault. Up and All are one list, and under All each row names its state: "Down, Link
  to wan-1". An empty choice says "No port is up."
- **Order of the ports.** The one on the front of the device, so that a port keeps its place while its load changes.
  Those that are `physical` stand first. Then the names are compared piece by piece: numbers by their value, all other
  text without regard to capitals, a number before text, and a name that ends before one that goes on. `Gi1/0/2` stands
  before `Gi1/0/10`. Names that are the same this way are ordered by `if_index`.
- **Errors that are not known.** When the question about the errors was not answered, the ports have "The errors of
  the ports could not be loaded." and a way to load them again. A user who may not see measurements is not told so.
- **Drawing of the ports.** The first 48 whose `interface_kind` is `physical`, by `if_index`. Without a physical one
  there is no drawing.
- **Rows of ports on the page of a device.** Below the drawing stand the three ports with the highest load, "Busiest
  now", and none without a load. A device with at most three ports has all of them as rows, with neither a drawing nor a
  list: those that are up first, then the others in the order of the groups.
- **Line about the faults.** One row below the ports that work, and never a list before them: "2 ports are down, 2 have
  errors". It counts all ports, and has the name of a single one: "eth51 is down, eth2 has errors". There is none
  without a fault, and none for a few ports, whose rows say it.
- **Title of the ports.** It says how many are up, and counts all physical ports, also those that are not drawn, or all
  ports when none is physical. The first that is true:
  1. A single port: "eth0 is up", "eth0 is down", "eth0 has no link", "eth0 is switched off", "The state of eth0 is
     unknown". But when the only physical port is down and the line about the faults is there, that line has its name,
     and the title counts all ports: "4 of 5 ports are up".
  2. The state of all is unknown: "The state of 4 ports is unknown".
  3. "29 of 48 ports are up", "1 of 48 ports is up", and "29 of 48 ports are up, 4 unknown".
- **More ports than one answer has.** The interfaces of a device are asked for at most 200 at once. When there are more,
  the title says "188 of the first 200 ports are up", and the line "2 of the first 200 ports are down, 1 has errors".
  The choices of the list have no numbers then, because the server does not count ports. It finds those of each choice,
  page by page, with the entries `ports_up`, `ports_not_up` and `ports_all` of `page_queries.json`. They keep its order,
  without groups, and each row under Down names its state. The server does not find a port that never reported a state
  with either of the first two, and Down says so: "Ports that never reported a state are only under All." When the next
  page fails, the ports that are here stay, the user reads why without scrolling back, and "Try again" asks only for
  that page.
- **Ports of an offline device** are those of the last reading, "As of 11:42", in past words: "39 of 48 ports were up",
  "2 ports were down". They have no load, so none of them has a row there when there are more than three.
- **Page of a port.** Its state in the word of the list, with the speed when it is up: "Up, 1 Gbit/s", "Down",
  "No link". Below it its alias. Then "Traffic" with the choice "In" or "Out", which has its value, its moment, its
  range and its failure like a measure of a device, and "Facts" with "Copy all". The page of a user who may not see
  measurements has no traffic. A usual type has a plain word: "Ethernet" for `ethernetCsmacd`. The row of a port does
  not have its errors, so the page of a port with errors says "Up". For a device that was offline when the page was
  opened, the time of the last reading stands below the state: "As of 11:42".
- **Measures.** Reply time, CPU, Memory and Disk (average), as far as the last 24 hours have a measurement. The page
  begins with the one that the alert of its answer bar is about, else with the first. The chosen
  moment is the last measurement at first, also after another range. A moment without one has "No measurement". A
  range without any keeps its choices and has "No measurements in this time." The three of the agent are one request.
  Some checks run less often than once in a bucket. So a step is the length of a bucket, or the median time between two
  measurements when that is longer. A line has a gap where two are more than 2.5 steps apart, and a moment has the
  nearest measurement within half a step.
  The points of a chart come with the oldest first, whatever the query asks for. The traffic of all ports together is
  not known.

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
    `pause`, `skip` (`seconds`: 10 or -10). `scrub` (`time`, null when the finger is lifted): the finger is on the
    timeline. `play_for`
    (`seconds`): so much is played. `player_fails` (`status`): the server refuses the media with this
    status.
- `expect`:
  - `title`, `message` and `actions` are also those of a camera. `parts` are the parts of its screen.
  - `live`: `Connecting`, `Live`, `Reconnecting`, `Ended`, `Not opened`, `Off` when the installation has no live
    view, or null without the permission for it. The screen has no word for `Not opened` and `Off`.
  - `stills`: of each tile in sight, or of the camera that is open, `captured_at`, or `message` when
    there is none. A tile that waits for its first answer is not listed. An open camera has none while
    its picture is shown. `age` is how old the picture is.
  - Of the list: `sentence` (null when nothing was counted, and with a search or a filter), `states` (the text with
    the state in each row), and `more_not_online`, the way to those that have no place, which `press` opens.
  - `recorded`: the recorded parts of the day, as times of the day. `player`: `state` (`paused`, `playing`, `gap` when
    nothing was recorded there, `failed`), `at`, and `next`, the recorded time that is offered in a gap. `gaps`:
    `from`, `to` (null while it goes on), `length` and `reason` of each. `thumbnail`: what stands under the finger:
    `picture`, a sentence, or null.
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
- **Ended** is only for a live view that had a picture since it was opened, and stopped. Its word stands on the screen.
  One that never had a picture is `Not opened`, also when it had a connection. The sentence below the picture says why.
  Try again, and the return from the background, open it anew.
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
- **List.** The tab asks for the number of cameras in each state, for the first 24 that are not online, and for a page
  of those that are. Without a camera of a kind it does not ask for them. The texts are `cameras_by_state`,
  `cameras_not_online_first` and `cameras_online` of `page_queries.json`. When more than 24 are not online, "48 more
  are not online" stands behind them and chooses the filter Not online. With a search or a filter, or when the counts
  do not come, there is one list by name, as in `queries.json`.
- **Order.** Offline, Unknown, those with another word, Online, each by name. Home of a user with only cameras has the
  same order and the same requests.
- **Sentence.** "6 of 24 cameras are not online" with the numbers of the server, "are offline" when all of them have
  the word Offline, and "All 24 cameras are online". Without the counts it is about the cameras of the list: "2 of 14
  cameras are offline", and while the list goes on about "the first 50 cameras". Those that are not online stand first
  on their page then.
- **State.** A camera that is not online has the time of its `last_activity_at`: "Offline, last active 3 h 10 min ago",
  unless that was in the last 2 minutes. The server does not say since when it is offline. On a tile the second half has
  its own line, and a camera that is online has no word for it.
- **No cameras.** "No cameras yet. Open host01.example.com on a computer. In the settings, give an agent the plugin for
  your cameras or their recorder." There is no search and no filter then.
- **Still.** The server keeps the last picture for 24 hours, also of a camera that is offline. Every still has its
  age: "3 h 10 min ago". The site of a camera is not known.
- **Day.** The view asks for the day of the recordings as soon as a camera opens, because the day stands below the
  live picture. The scenarios of the live picture leave that out.
- **Go to time.** The user chooses an hour and a minute, which are those of the day that is open. When the clocks go back
  and the hour is there twice, it is the one that is nearer to the position.
- **Gaps.** The time between two recorded parts of the day, with its length. Before the first part and after the last
  one there is a gap only where the server has one, so far as it touches the day. One that the server has as open ends
  now, whatever its `effective_end_us`, and has no end only on the day of now. A day without any
  recording has its sentence and no gaps. The reason stands there only when the reports of the server cover the whole
  gap, with a second to spare at each end, and all have the same word: `source_unavailable` "No
  video came from the camera", `run_stopped` "The recording stopped", `nvr_refused` "The recorder gave no video" and
  `archive_capacity_exhausted` "The storage was full". Any other has none. Parts that are at most one second apart
  are one.
- On a tablet that has the list beside the page, the first row opens by itself.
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

On the page of a camera the same reason does not stand twice. While a sentence below the picture says why there is no
live picture, the place of the missing still has only "No picture." when its reason is the same, and when it is "The
camera did not give one." Another reason stays there.

A thumbnail of a busy server has the sentence "The server is busy."

Why a live view is `Ended` or `Not opened`:

| Cause | Sentence |
| --- | --- |
| `agent_offline`, whatever its `message` | The agent of this camera is offline. |
| The server refuses with 409 or 422, and has another `message` | That message |
| 403, or 404 to the request that opens the relay | The camera could not be opened. |
| The relay is not ready after 30 seconds, and it is no try to reconnect | The camera did not answer in time. |
| Anything else before there was a connection | The camera could not be opened. |

The browser gives out `code-1`, `code-2` and so on. All values are invented.

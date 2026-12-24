The owner approved all five steps on 2026-12-23. Steps 1 to 4 wait for the **app
branches**, those with the Shift design, `contracts/mobile/state_queries.json` and
`contracts/mobile/page_queries.json`.
Step 5 can go in now. The first task of each step is its measurement against the goals of
design D1. When a goal is missed on one of the two stores, look for the cause first and
write the result into the design. Leaving the part out is the last choice, and the owner
makes it.

## 0. Invented data for the measurements
Goes in with the first step. Extends the script of `add-mobile-state-and-place`, task 3.1, if that is merged.
- [ ] 0.1 Write the data of design D1 into a scratch installation, once with StarRocks and once without. No real names, addresses or sizes.
- [ ] 0.2 A command that sends one query text 100 times, alone and beside the outage load of Home, follows `next_cursor` to the end, and reports the times of each page and of the whole walk, failed requests and the size of each answer.

## 1. A device: 90 days of availability
- [ ] 1.1 Measure the query of design D2 for a quiet device and for one with 600 changes, in two pages.
- [ ] 1.2 Change the scenario `device_availability.json` and its rules in the README to 90 days; add a history younger than 90 days, and a device with 600 changes in two pages, all of which are shown.
- [ ] 1.3 Both apps: 90 days in the query, the title, the line and the list "All times", after design D2. Both follow `next_cursor` until they have all changes of the 90 days, and draw only then.
- [ ] 1.4 Both apps: ask again after 5 minutes, or at once when the device row has a new time of change.
- [ ] 1.5 `device_history` in `contracts/mobile/page_queries.json`, and the UI test of each app. It belongs to the feature `devices.detail`.

## 2. A port: its busiest hour
- [ ] 2.1 Measure the traffic query that the port screen sends today, for 24 hours.
- [ ] 2.2 Shared scenarios: in and out with different hours; an hour with a missing quarter; a running hour that already has four points; a first hour of which only a part was asked for; a time zone with a half hour; a port without traffic; a range other than 24 hours.
- [ ] 2.3 Both apps: count the hour from the points of the chart after design D3.
- [ ] 2.4 Entry in `mobile/features.json` that is done on both apps, and a UI test in each app.

## 3. Home: outages of the last 24 hours
- [ ] 3.1 Measure the two queries of design D4, with 2,000 outages in four pages and their devices in requests of 200. Look at the Postgres plan too: the table has no index on the time alone. An index would be server work, so ask the owner before adding one.
- [ ] 3.2 Shared scenarios: outages at two sites; no outage; outages in several pages; more than 200 devices with outages, with their tags in several requests; 6 sites, of which 2 share the line "Other sites"; no `site` tags; an outage that began before the 24 hours; a device that is no longer in the list; Home that turns from green to red; a user without `devices.view`; a failed page.
- [ ] 3.3 Both apps: the lines after design D4 on the green Home, with the sentence for screen readers. The lines appear only when all pages and tags are there. The last line of `DayLanes` can have outages and has no number. A failed request leaves the lines out and does not change the rest of Home.
- [ ] 3.4 The queries in `contracts/mobile/state_queries.json`, an entry in `mobile/features.json` that is done on both apps, and a UI test in each app.

## 4. Device list: reply time in each row
- [ ] 4.1 Measure the query of design D5 with 100 devices, for ping and for sweep. When only the line is too slow, measure the value alone and ask the owner.
- [ ] 4.2 Shared scenarios: ping only; sweep only; both; no reply time; an offline device; a device that is swept once an hour, just after the sweep and 30 minutes later; two points more than 15 minutes apart; a hole in the line; a user without `observability.metrics.view`, for whom nothing is asked; a failed request.
- [ ] 4.3 Both apps: value and line after design D5, for the loaded pages of the list Devices. The list is there first and never waits for the values.
- [ ] 4.4 The query in `contracts/mobile/page_queries.json`, the rule for a row in the README of the scenarios, an entry in `mobile/features.json` that is done on both apps, and a UI test in each app.

## 5. Alerts by hour, counted by the server
Server.
- [ ] 5.1 Measure the SQL of design D6 by hand with the invented alerts, before it is built in, for 24 hours and for 90 days.
- [ ] 5.2 Bare `time` as the only group of `in:alerts stats:"count() ..."` in `rust/srql/src/query/alerts.rs`, after design D6: the step from the range, rows with `bucket`, the count and `step`, and 0 for steps without alerts. `by time:<duration>` stays refused with an error that names `by time`. The plan marks the answer as complete, and `translate.rs` and `engine.rs` then return no `next_cursor`, no `prev_cursor` and no `pagination.limit`.
- [ ] 5.3 Translation tests: accepted text; the step for 1 hour, 24 hours, 7 days and 90 days; a second group, a missing `time:` range and `by time:1h` are refused; `limit:` does not change the answer, and with `limit:1` the translation, the engine and the web answer carry no cursor; the other groups are unchanged and stay largest first.
- [ ] 5.4 Database test with its own alerts: right counts, a step with 0, 600 alerts in one hour, an alert exactly on a boundary counted once, and the sum of all steps equal to the number of alerts of the range. The test deletes its rows.
- [ ] 5.5 SRQL reference, with the note that `limit:` has no effect on `by time` and that resolved alerts are deleted after the retention time.
- [ ] 5.6 `Definition.selects_field?/2` in `elixir/web-ng/lib/serviceradar_web_ng/dashboards/definition.ex` accepts `bucket` for bare `by time`, with a test that a line panel with this query and `time_field: "bucket"` is valid; and a test that the mobile panel route returns this answer.

Apps.
- [ ] 5.7 A contract file with this panel; both apps draw it, with the hour of 0, in the same pull request. It belongs to the feature `dashboards.panels`.

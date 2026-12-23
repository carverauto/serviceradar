A section starts only after the owner has approved it. Server and app parts are separate
pull requests. "Waits for" names what must be merged first:
- **mobile server** = the branch of `add-mobile-oauth-and-api`, with the mobile routes and
  the first files of `contracts/mobile/`.
- **app branch** = the branch with the Shift design, with both apps and
  `contracts/mobile/state_queries.json`.

## 1. Worst alerts first
Server. Goes in now, and before a release contains the mobile routes.
- [ ] 1.1 Sort severity by rank in `rust/srql/src/query/alerts.rs`, as first and as later sort key.
- [ ] 1.2 Translation tests for `asc`, `desc` and no direction, in both positions.
- [ ] 1.3 Database test: 100 critical alerts and one emergency; `in:alerts status:(pending,escalated,acknowledged) sort:severity:desc,status:desc,triggered_at:desc limit:100` returns the emergency first. Show that it fails without 1.1. The test deletes its rows.
- [ ] 1.4 SRQL reference: `desc` is worst first, also when no direction is written; `asc` starts with info.

Apps. Waits for the app branch and 1.1.
- [ ] 1.5 `sort:severity:desc` in the query of the open alerts, in `state_queries.json` and in the scenario files that repeat it.
- [ ] 1.6 Alerts that nobody has: by severity rank, then oldest first. This order decides the red band, the red bar on the other tabs and the alert that Home names. The length in that sentence belongs to the same alert.
- [ ] 1.7 Test in both apps: three older critical alerts and one new emergency, nobody has any; the emergency is first in the band.

## 2. Resolved alerts stay and are in order
Server. Goes in now.
- [ ] 2.1 Cleanup counts from `resolved_at`, or `triggered_at` when it is empty.
- [ ] 2.2 Database test: an alert raised 10 days ago and resolved now stays; one resolved before the cutoff goes; an open one stays. Show that the first case fails without 2.1.
- [ ] 2.3 `sort:resolved_at` with empty values last in both directions, and `id` as tie break in exactly `sort:resolved_at:desc,triggered_at:desc,id:desc`. Tests, SRQL reference, sort list in the web catalog.
- [ ] 2.4 SRQL reference: `time:` on alerts means the time raised.

Apps. Waits for the app branch and 2.3.
- [ ] 2.5 List Resolved asks `in:alerts status:resolved sort:resolved_at:desc,triggered_at:desc,id:desc`, without `time:`, in pages as today. Add the text to `state_queries.json`.
- [ ] 2.6 Its number asks `in:alerts status:resolved stats:"count() as alerts by status" limit:1`, without `time:`. Change `alerts_resolved_count` and the scenario files that repeat it.
- [ ] 2.7 Test in both apps: an alert raised 10 days ago and resolved now is the first row of Resolved.

## 3. Measure Home in an outage
Goes in now; the query texts are copied from the app branch.
- [ ] 3.1 Script with invented data: 10,000 devices of which 500 are offline in 5 sites, 1,000 open alerts, 300 callers with an account each. Every caller asks the outage queries of Home once a minute for 5 minutes, and pulls to refresh once in that time.
- [ ] 3.2 Run it on a scratch installation with the default 3 web nodes. Record response times, failed requests, database queries a minute and the slowest query.
- [ ] 3.3 Compare with the limit in design D4 and write the result there. If it is missed, propose the follow-up of D4 as its own change.

## 4. Neighbours of a device
Server. Waits for the mobile server.
- [ ] 4.1 `GET /api/mobile/v1/topology/devices/:uid/neighbors` from the Postgres tables of Atlas, with the link kinds of design D5; entry in the `mobile` allowlist.
- [ ] 4.2 Feature `atlas` in bootstrap.
- [ ] 4.3 Tests: limit and total count devices and not links; offline first; two links to one neighbour; a stale link with its time; a probable link is marked; external networks and tunnels are left out; a neighbour without a live device row is left out and not counted; unknown device; missing right; Atlas off; no map yet.
- [ ] 4.4 API description and contract fixture.

Apps. Waits for the app branch and 4.1.
- [ ] 4.5 "Connected to it" on a device and on an alert, with "Map changed ..." and the time.

## 5. Apps only, no server work
Waits for the app branch.
- [ ] 5.1 Docs page: the device tags `site` and `room`, how to set them on many devices at once, that a camera takes both from its own device, and that this is not the `site` of Prefix Tags. This page can go in now.
- [ ] 5.2 On an alert, the camera with the same `site` and `room`; left out when a tag is missing.
- [ ] 5.3 Device: 90 days of availability, and the busiest hour of a port in 24 hours.
- [ ] 5.4 Device list: newest value and line in a row.
- [ ] 5.5 Home: 24 hour lines from `in:device_availability_history`; say so when the list is cut.
- [ ] 5.6 Dashboards: busy hours, and alerts by hour counted on the phone.
- [ ] 5.7 Before each of 5.3 to 5.6: check that the query exists and time it with the data of 3.1. When it is too slow or the server cannot answer it, leave the part out and record the gap.

# Change: Server work for the state and place of things on the phone

## Why

The approved phone design (Shift) says first what is broken and where. Most of it works
with queries the server already answers. Two defects and two open points remain:

- With 100 or more open critical alerts, an emergency is missing from the open alerts on
  the phone, because the server sorts severity as text. Home then does not speak about it.
- An alert that was open for more than three days is deleted within about an hour after
  it is resolved.
- Nobody has measured how fast Home is on a large installation.
- The phone cannot say well what is connected to a failed device.

## Decisions for the owner

1. Is `sort:severity:desc` worst first? Advice: yes.
2. Repair the resolved alerts on the server and in the apps? Advice: yes.
3. Measure Home first and build help only if it is too slow? Advice: yes.
4. Build a route for the devices connected to a device? Advice: yes, as the last step.
5. The apps read the place from the device tags `site` and `room`. Is that right?
   Advice: yes. Without the tags the phone shows no place and does not guess.

## What Changes

Each step can be refused alone. The server part can go in now, except in step 4. The app
part waits for the app branches.

### 1. Worst alerts first

- **On the phone:** the emergency reaches the phone and stands above critical alerts in
  the red band. Today the apps treat both as one level and put the oldest first.
- **Cost:** a small change on the server and in each app.
- **Your choice:** `desc` as worst first works like events, and a plain `sort:severity`
  then also shows the worst first. The apps, which send `asc` today, change one word.
  Or `asc` as worst first: the apps keep their query, but a plain `sort:severity` shows
  info alerts first.
- **Cheaper:** the apps ask one more query for emergencies on every refresh.

### 2. Resolved alerts stay, and the last one resolved is on top

- **On the phone:** the list Resolved shows what ended last, also when it was raised ten
  days ago. Its number counts the same alerts.
- **Cost:** a small change on the server and in each app. Resolved alerts are kept for the
  retention time (3 days by default), now counted from their end.
- **Cheaper:** repair only the server cleanup. The alert can then be opened, but the list
  still leaves it out when it was raised more than 7 days ago.

### 3. Measure Home in an outage

- **We have not measured this yet.** By arithmetic, 300 open phones ask 15 to 35 queries
  a second.
- **Now:** a load test with invented data and a limit that is written down first. No
  change for users.
- **Later, only if the limit is missed:** phones share one recent answer. That is a
  change of its own, and you will be asked again.
- **Cost:** one test script and a scratch installation for a day.
- **Cheaper:** wait until somebody reports a slow Home.

### 4. What is connected to this device

- **On the phone:** for a failed switch, the devices connected to it, on which port, and
  which of them are offline. A tap goes on to the next device.
- **Limit:** about three hours after the last contact, or later, links to other switches
  can be gone from the list. Attached computers and hosted guests stay.
- **Cost:** one new read route, about 7 files. It needs the mobile routes merged first.
- **Cheaper:** two or three existing queries and no server work. They give the current
  links to other switches with their state, and lose them after the same time. Attached
  computers come only where an integration or a person records the switch port of a
  device. Or hide the entry, as the design allows.

## Impact

- Affected specs: `srql`, `observability-signals`, `mobile-api` (archive after
  `add-mobile-oauth-and-api`), `mobile-observability` (archive after
  `add-mobile-dashboards-and-observability`).
- Affected code: the alerts query, the alert cleanup, one mobile route, docs, both apps.
- **Behaviour change:** saved `in:alerts` queries that sort by severity get a new order.
  `desc`, also when no direction is written, starts with emergencies; today it starts with
  warnings. `asc` starts with info; today it starts with critical.
- No migration, Helm value or permission. No step writes or moves metrics.

## Possible without server work, but in no change until now

90 days of availability, the busiest hour of a port, busy hours, alerts by hour, newest
value and line in a device row, 24 hour lines on Home. Section 5 of the tasks lists them.
What other changes cover already is listed in the design.

## Not now

No change covers these yet:

- Motion marks on phone recordings, and one time line for several cameras.
- An off switch per severity and quiet hours per phone. The section stays hidden.
- The tree of a site in Atlas, with link rates.
- Alerts counted by site on the server. The app groups the alerts it has.
- Demo sign-in, a code to scan, a setup link by e-mail.

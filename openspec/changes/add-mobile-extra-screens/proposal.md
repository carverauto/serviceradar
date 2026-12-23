# Change: Five small additions to the phone screens

## Why

The approved phone design (Shift) shows a few things that no change covers yet: how
reliable a device was in 90 days, when a port is busiest, the outages of the last day on
Home, a value in each row of the device list, and alerts by hour. This change says for
each one what the server can answer today, what it costs, and what is better left out.

Nothing here has been measured yet. All sizes below are arithmetic.

## Decisions for the owner

1. 90 days of availability of a device instead of 7? Advice: yes.
2. The busiest hour of a port? Advice: yes.
3. Outages of the last 24 hours on the green Home? Advice: yes. One line for each site
   or one line for everything? Advice: one for each site.
4. Reply time in each row of the device list? Advice: yes, but as the last app step. It
   costs the most, and it shows nothing for devices that are only swept once an hour,
   which is the default.
5. Alerts by hour, counted by the server? Advice: yes, if you want this chart at all.
   A count on the phone would be wrong on a bad day.
6. Are the limits right? 95 of 100 answers come within 1 second, and within 2 seconds
   while many phones open Home in an outage. No request fails, and no answer is larger
   than 1 MB. With and without StarRocks. The limits can change before a measurement, not
   after it.

## What Changes

Each step can be refused alone, and none needs another one. Every step begins with a
measurement on invented data, against a limit that is written down first. When the limit
is missed, that part is left out and the screen stays as it is today. Both apps get each
step in the same change.

### 1. A device: 90 days of availability

- **Today:** the new app branch, not merged yet, has one line of the last 7 days with
  "99.8% online in 7 days" and "1 outage". Time for which nothing is recorded is drawn as
  unknown.
- **On the phone:** the same line and the same words for 90 days.
- **Limits:** the server records this since the middle of November 2026, so for most
  devices the 90 days are not full before February 2027. Until then the phone writes
  "99.8% online in the known 33 days", as it does today for a shorter time. Without StarRocks the server keeps the
  changes for only about 14 days, so older outages are missing there and the known time is
  shorter.
- **Cost:** no server work and no further request, but a longer answer: up to 500 changes,
  which is about 250 outages, instead of 100. If there are more, the phone says that it
  shows only the newest.
- **Cheaper:** leave it at 7 days, or take 14 days, which both kinds of installation have.

### 2. A port: its busiest hour

- **On the phone:** under the traffic chart of a port, "Busiest hour: 09:00 to 10:00, 592
  Mbit/s in", and the same for out.
- **Limits:** it is the mean of an hour, not the highest moment, so the phone never says
  "peak". The hour that is still running does not count. The line is there only while the
  chart shows 24 hours. That is how the chart opens.
- **Cost:** no server work and no extra request. The phone counts it from the chart.
- **Cheaper:** leave it out; the chart shows roughly the same.

### 3. Home: outages of the last 24 hours

- **On the phone:** on the green Home ("All 214 devices are online"), one line for each
  site that had an outage. A block shows when it was and how long it took; a deeper block
  means more devices. The other sites share one line. When something is offline or unknown
  now, or an alert is open, Home stays as it is today, without these lines. The design
  also draws them on the empty Alerts page and on Home with a small fault; that is not
  part of this step.
- **When the list is cut:** the phone asks for at most 500 entries, one for each device and
  outage. If there were more, the lines begin later and say "Only since 14:20". If more
  than 200 different devices were offline, there is one line for all sites.
- **Cost:** no server work. One or two more requests, at most every 5 minutes and only
  while Home is green. Sites need the device tag `site`; without it there is one line.
- **Cheaper:** always one line for everything. That saves the second request, but does not
  say where the outage was.

### 4. Device list: reply time in each row

- **On the phone:** an online device shows "2 ms" and a small line of the last hour. An
  offline device keeps "17 min, since 02:14". A device without a recent reply time keeps
  "Online for 44 days".
- **Limits:** only devices that are pinged at least every 5 minutes have a value. A check
  of its own runs every minute by default, but a network sweep only once an hour. One kind
  of value for all rows, as the mean of a few minutes. The design shows other values too,
  such as CPU, but the server cannot give several kinds for a page of devices in one
  answer.
- **Cost:** no server work. One or two more requests for each page of 100 devices, at most
  every 5 minutes, with up to 1,300 points in an answer. This is the heaviest reading in
  this change, because the server goes through every single ping of the last hour.
- **Cheaper:** the value without the line. The server then reads a quarter as much.

### 5. Alerts by hour, counted by the server

- **On the phone:** a dashboard can have a chart "Alerts by hour". Somebody adds it once
  on the web, and then it is on the web and on both phones. The apps need no new screen.
- **Limits:** one line for all alerts, or for one severity. The bars in two colours of the
  design are not part of this. Resolved alerts are deleted, by default 3 days after they
  were raised, so the chart is right for 24 hours but not for a week.
- **Cost:** a small server change: one more way to group alerts in SRQL, with tests and
  docs. No migration.
- **Cheaper:** no chart. The number of open alerts and the last 12 hours on Home stay.

## Not proposed

- **Alerts by hour counted on the phone.** The phone reads at most 500 alerts. In a bad
  outage there are more, and then the early hours would show 0 although alerts were
  raised. Step 5 does it correctly. Also, a dashboard belongs to the person who made it on
  the web; the app does not add panels of its own.
- **Busy hours (7 days by 24 hours) on a dashboard.** The server has no right answer for
  the traffic of a whole installation: flows need StarRocks and show only devices that
  export flows, and the sum over all ports by hour comes out too high. The mean CPU works,
  but devices with many cores count more. A new kind of panel would also need the web
  editor, the server and both apps. **Instead:** a normal line panel with the mean CPU by
  hour for 7 days should work today without any change. I have not tried it.
- **The highest load of 24 hours for every port**, which the design shows in the port
  list. The new app branch has the load of the last 30 minutes there, and sorts by it. For
  24 hours and 48 ports the server would read about 140,000 values and send about 2,300
  rows each time somebody opens the switch. It needs a server answer with one row for each
  port, as a change of its own.
- **Several values in a row of the device list**, such as CPU and reply time. Needs one
  request for each kind of value, or server work.
- **90 days without StarRocks.** The server would have to keep the history in Postgres for
  90 days instead of 14. That is a small change, but it makes every such database larger.
  Ask for it when a customer without StarRocks misses it.

## Impact

- Affected specs: `mobile-observability` (archive after
  `add-mobile-dashboards-and-observability`), `srql` (step 5 only, archive after
  `add-srql-alerts-stats`).
- Affected code: the device screen, port screen, Home and device list in both apps,
  `contracts/mobile/`, `mobile/features.json`; for step 5 `rust/srql/src/query/alerts.rs`
  and the SRQL reference.
- No migration, no Helm value, no new permission, no new route. No step writes metrics.
- Replaces the tasks 5.3 to 5.7 of `add-mobile-state-and-place`.

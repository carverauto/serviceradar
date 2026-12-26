---
title: Size Edge Storage for Outages
---

# Size Edge Storage for Outages

At an edge site, collectors write to a NATS leaf at that site. When the site
loses its connection to ServiceRadar, the leaf keeps storing what the collectors
receive. How many days it can keep depends on how much data the site produces
and on the limits you set. The defaults suit small sites and short outages.

Use this page to choose those limits from the number of devices and the longest
outage you want to survive.

:::warning
Messages stored during an outage are not sent to ServiceRadar automatically yet.
Current releases keep them on the leaf, and only messages received after the
connection returns arrive in ServiceRadar. Automatic delivery is tracked in
[issue #7836](https://github.com/carverauto/serviceradar/issues/7836). The limits
on this page decide what is still on the leaf to deliver.
:::

## What the leaf stores

| Stream | Data | Default limits | When the stream is full |
|---|---|---|---|
| `events` | Syslog, SNMP traps, OpenTelemetry | 2 GiB and 30 minutes if OpenTelemetry is enabled, otherwise none | Oldest messages are deleted |
| `flows` | NetFlow, sFlow, IPFIX | 3 GiB and 6 hours, or 2 hours if the collector package was installed first | Oldest records are deleted |
| `ARANCINI_CAUSAL` | BMP routing updates | 2 GiB and 24 hours | New updates are refused |

All streams share the leaf's store, which is 10 GB by default. When the whole
store is full, the leaf refuses new messages for every stream, including those
that would otherwise delete their oldest data.

Three things to know before you plan:

- **The first limit reached wins.** Raising the size does nothing if the age limit
  is still 30 minutes, and the other way round.
- **`events` is shared.** Busy OpenTelemetry traces or metrics can push out syslog
  and traps. Add them up when you size it.
- **Without OpenTelemetry, `events` has no limit of its own.** It keeps growing
  until the store is full, also while the site is connected, and then blocks the
  other streams too. Check the use of such a leaf regularly, and raise its store
  before it fills up.

## What leaf storage does not cover

- **The agent's own checks.** ICMP and MTR checks do not run while the agent
  cannot reach ServiceRadar. System metrics and SNMP polls keep only their most
  recent samples, in memory. No setting on this page changes that.
- **OTLP over gRPC to a managed collector.** Port 4317 stops accepting data about
  30 seconds after the site disconnects. Send to the HTTP port, 4318, which keeps
  working.
- **Certificates.** They last 90 days by default and are renewed after 60, so a
  healthy site can stay disconnected for about 30 days. With a shorter lifetime,
  plan for a third of it.

## Step 1: Estimate how much the site stores

### Syslog and traps

This table assumes that a device sends one message every 10 seconds on average
and that a stored message takes 500 bytes.

| Devices | Per day | 3 days | 7 days | 14 days |
|---|---|---|---|---|
| 100 | 0.5 GB | 1.5 GB | 3 GB | 6 GB |
| 500 | 2.5 GB | 6.5 GB | 15 GB | 30 GB |
| 1,000 | 4.5 GB | 13 GB | 30 GB | 60 GB |
| 5,000 | 22 GB | 65 GB | 150 GB | 300 GB |
| 10,000 | 43 GB | 130 GB | 300 GB | 600 GB |

The assumption fits switches, routers and access points at normal log levels.
Firewalls that log every connection can send hundreds of messages a second each,
so calculate those separately.

### Flows

Flow volume depends on traffic, not on the number of devices. This table assumes
250 bytes for a stored flow record.

| Flow records per second | Per day | 3 days | 7 days | 14 days |
|---|---|---|---|---|
| 100 | 2.2 GB | 6.5 GB | 15 GB | 30 GB |
| 1,000 | 22 GB | 65 GB | 150 GB | 300 GB |
| 10,000 | 220 GB | 650 GB | 1.5 TB | 3 TB |

### Any other rate

```text
GB per day = messages per second x bytes per message x 86,400 / 1,000,000,000
```

OpenTelemetry volume varies too much for a table. Measure it.

### Measure a running site

A measurement is better than either table. On the leaf host, note the size of
each stream, wait an hour of normal activity, and look again:

```bash
sudo sh -c 'du -sB1 /var/lib/nats/jetstream/jetstream/*/streams/*'
```

The growth in one hour times 24 is the daily volume. A stream that has reached a
limit no longer grows. If it reached its age limit, divide its size by that age
instead: 1 GB in a stream limited to 6 hours is 4 GB a day.

Round up. Devices often log more than usual during an outage.

## Step 2: Choose the limits

1. **Age:** the longest outage you want to survive, plus one day.
2. **Size of each stream:** daily volume times the age in days.
3. **Leaf store:** the sum of all stream sizes divided by 0.85.
4. **Disk:** the file system that holds `/var/lib/nats` needs more free space than
   the leaf store. Nothing checks this for you.

### Example

A site has 1,000 devices, OpenTelemetry enabled at a low rate, and 200 flow
records per second. It should survive 3 days, so the age is 4 days.

| Setting | Calculation | Value |
|---|---|---|
| `events` size | (4.5 GB syslog + 0.5 GB OpenTelemetry) x 4 | 20 GB |
| `flows` size | 4.4 GB x 4 | 18 GB |
| `ARANCINI_CAUSAL` size | default | 2.2 GB |
| Leaf store | 40.2 GB / 0.85 | 48 GB |

## Step 3: Set the limits

Change the leaf first. It refuses a stream that is larger than its store can
hold.

### On the leaf host

Set `max_file_store` in the `jetstream` block of `/etc/nats/nats-server.conf`:

```text
jetstream {
    store_dir: /var/lib/nats/jetstream
    max_file_store: 48G
```

Keep the other lines as they are, then restart the leaf. Stored messages are
kept.

```bash
sudo systemctl restart serviceradar-nats
```

`SERVICERADAR_NATS_MAX_FILE_STORE` in `jetstream-sizes.env` has no effect on a
leaf.

### On each collector host

**Sizes** go in `/etc/serviceradar/jetstream-sizes.env`, in bytes. Create the file
if the collector runs on a different host from the leaf. Without it, the flow and
BMP collectors ask for 10 GiB each, which the default leaf store cannot hold.

```bash
SERVICERADAR_JS_EVENTS_MAX_BYTES=20000000000
SERVICERADAR_JS_FLOWS_MAX_BYTES=18000000000
SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES=2147483648
```

**Ages** go in each collector's own configuration, in seconds. Four days is
345600.

| Stream | File | Setting |
|---|---|---|
| `events` | `/etc/serviceradar/otel.toml`, in `[nats]` | `max_age_secs = 345600` |
| `flows` | `/etc/serviceradar/flow-collector.json` | `"stream_max_age_secs": 345600` |

The `events` size and age apply only while OpenTelemetry is enabled in
`/etc/serviceradar/log-collector.toml`. The syslog and trap collectors do not set
limits.

Leave the BMP age at 24 hours. That stream refuses new updates when it is full
and closes the router's BMP session, so a longer age makes that more likely.

Restart the collectors you changed:

```bash
sudo systemctl restart serviceradar-log-collector
sudo systemctl restart serviceradar-flow-collector
```

### After a reinstall

Package upgrades keep these files. Running
`serviceradar-cli edge install leaf` again resets `max_file_store`, and
`serviceradar-cli edge install collector` resets the `[nats]` section of
`otel.toml`. Set them again afterwards.

## Step 4: Check the result

```bash
sudo journalctl -u serviceradar-log-collector -u serviceradar-flow-collector \
  --since "10 minutes ago" | grep -iE "max_bytes|insufficient"
```

- A line with `max_bytes` shows the size the collector applied.
- `insufficient storage resources available` means the stream sizes do not fit in
  the leaf store. Raise `max_file_store`, or lower a stream size.
- `insufficient resources` means the leaf store is full and new messages are being
  refused. Raise `max_file_store`.

Check free disk space again after a week of normal use.

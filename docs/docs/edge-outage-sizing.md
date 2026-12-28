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
For an enrolled leaf with a unique JetStream domain and a configured hub
source, the hub copies the backlog when the connection returns. Verify that
the hub stream lists the leaf as a source and that its lag falls after
reconnect. A local acknowledgement alone does not guarantee delivery. The
hub cannot recover messages that expired or were evicted on the leaf first.
:::

## What the leaf stores

| Stream | Data | Default limits | When the stream is full |
|---|---|---|---|
| `events` | Syslog, legacy JSON traps, OpenTelemetry | 2 GiB by default. OpenTelemetry also sets a 30-minute age limit | Oldest messages are deleted |
| `flows` | NetFlow, sFlow, IPFIX | 3 GiB with `jetstream-sizes.env`, otherwise 1 GiB or 10 GiB (see Step 3); 6 hours, or 2 hours if the collector package was installed first | Oldest records are deleted |
| `ARANCINI_CAUSAL` | BMP routing updates | 2 GiB with the packaged environment file, otherwise 10 GiB; 24 hours | New updates are refused |

All streams share the leaf's store, which is 10 GB by default. When the whole
store is full, the leaf refuses new messages for every stream, including those
that would otherwise delete their oldest data.

Three things to know before you plan:

- **The first limit reached wins.** Raising the size does nothing if the age limit
  is still 30 minutes, and the other way round.
- **`events` is shared.** Busy OpenTelemetry traces or metrics can push out syslog
  and legacy JSON traps. Add them up when you size it.
- **Check the stream owner.** Syslog and legacy JSON trap collectors apply
  the configured size only to an unclaimed stream. Without an override they
  keep any positive size, or set 2 GiB on a new or unlimited stream. They
  leave age limits and owner-managed sizes in place. OTLP traps use the
  separate, Core-managed `SNMP_TRAPS` stream.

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
| 100 | 0.5 GB | 1.5 GB | 3.5 GB | 6.5 GB |
| 500 | 2.5 GB | 6.5 GB | 16 GB | 31 GB |
| 1,000 | 4.5 GB | 13 GB | 31 GB | 61 GB |
| 5,000 | 22 GB | 65 GB | 155 GB | 305 GB |
| 10,000 | 44 GB | 130 GB | 305 GB | 605 GB |

The assumption fits switches, routers and access points at normal log levels.
Firewalls that log every connection can send hundreds of messages a second each,
so calculate those separately.

### Flows

Flow volume depends on traffic, not on the number of devices. This table assumes
250 bytes for a stored flow record.

| Flow records per second | Per day | 3 days | 7 days | 14 days |
|---|---|---|---|---|
| 100 | 2.2 GB | 6.5 GB | 16 GB | 31 GB |
| 1,000 | 22 GB | 65 GB | 155 GB | 305 GB |
| 10,000 | 220 GB | 650 GB | 1.6 TB | 3.1 TB |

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

The growth in one hour times 24 is the daily volume. This works only while a
stream is below both of its limits. If it is at its age limit but below its size
limit, divide its size by that age instead: 1 GB in a stream limited to 6 hours
is 4 GB a day. If it is at its size limit, use the incoming message rate and the
formula above. A full stream can show zero growth while replacing old messages.

Round up. Devices often log more than usual during an outage.

## Step 2: Choose the limits

1. **Age:** for `events` and `flows`, use the longest outage you want to survive
   plus one day. Keep BMP at 24 hours (see Step 3).
2. **Size of each stream:** daily volume times the age in days.
3. **Leaf store:** the sum of all stream sizes divided by 0.85.
4. **Disk:** the file system that holds `/var/lib/nats` needs more free space than
   the leaf store. Nothing checks this for you.

### Example

A site has 1,000 devices, OpenTelemetry enabled at a low rate, and 200 flow
records per second. For a 3-day outage, size `events` and `flows` for 4 days.
The example reserves the packaged BMP default separately.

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
if it is missing. Without a size override, the flow collector uses the value in
`flow-collector.json` (1 GiB if the package was installed first) or falls back
to 10 GiB if the setting is absent. The default 10 GB leaf cannot hold a
10 GiB stream.

```bash
SERVICERADAR_JS_EVENTS_MAX_BYTES=20000000000
SERVICERADAR_JS_FLOWS_MAX_BYTES=18000000000
SERVICERADAR_JS_ARANCINI_CAUSAL_MAX_BYTES=2147483648
```

For syslog and legacy JSON traps, use the same size on every host sharing
the stream. An empty variable counts as unset. Any other value must be a
positive integer in bytes. Whitespace alone fails startup.

**Ages** go in each collector's own configuration, in seconds. Four days is
345600.

| Stream | File | Setting |
|---|---|---|
| `events` | `/etc/serviceradar/otel.toml`, in `[nats]` | `max_age_secs = 345600` |
| `flows` | `/etc/serviceradar/flow-collector.json` | `"stream_max_age_secs": 345600` |

Only OpenTelemetry sets the `events` age limit at startup. Set `enabled = true` under
`[otel]` in `/etc/serviceradar/log-collector.toml`. At a trap-only site, read the
[backlog warning](#after-a-reinstall) before installing the managed OpenTelemetry
log collector against the same leaf. Then set the limits in its files.

Leave the BMP age at 24 hours. That stream refuses new updates when it is full
and closes the router's BMP session, so a longer age makes that more likely.

### Before upgrading or restarting collectors

Check the backlog. Applying a size below the stored bytes
immediately evicts the oldest messages. This includes the first start after
an upgrade from an unlimited stream. If you need that backlog, let it drain
or set a larger size that fits the store before upgrading.

Restart the collectors you changed. Include trapd at sites using legacy JSON
traps and the BMP collector at sites that use it.

```bash
sudo systemctl restart serviceradar-log-collector
sudo systemctl restart serviceradar-trapd
sudo systemctl restart serviceradar-flow-collector
sudo systemctl restart serviceradar-bmp-collector
```

### After a reinstall

Package upgrades keep these files. Running
`serviceradar-cli edge install leaf` again resets `max_file_store`, and
`serviceradar-cli edge install collector` resets the `[nats]` section of
`otel.toml`. Set them again afterwards.

:::warning
A newly installed or reinstalled OpenTelemetry collector starts at once with the
default 30-minute age, and deletes older messages from `events` before you can
set your limits. This also applies when you add one to a site. Do not do this
while the leaf holds messages you still need, for example during or right after
an outage.
:::

## Step 4: Check the result

On the leaf host, each stream's applied limits are in its `meta.inf` file:

```bash
sudo sh -c 'grep -oE "\"(max_bytes|max_age)\":-?[0-9]+" /var/lib/nats/jetstream/jetstream/*/streams/*/meta.inf'
```

`max_bytes` is in bytes, and -1 means no limit. `max_age` is in nanoseconds, and
0 means no limit; four days is 345600000000000.

If the values are not the ones you set, look in the collectors' log files for
errors or warnings. The files also hold older lines, so look at the newest ones:

```bash
sudo sh -c 'grep -iE "insufficient|failed to update stream|keeps max_bytes=|could not be created|configuration is managed elsewhere" /var/log/serviceradar/log-collector*.log /var/log/serviceradar/trapd*.log /var/log/serviceradar/flow-collector*.log /var/log/serviceradar/bmp-collector*.log 2>/dev/null'
```

- `insufficient storage resources available` means the stream sizes do not fit in
  the leaf store. Raise `max_file_store`, or lower a stream size.
- `insufficient resources` means the leaf store is full and new messages are being
  refused. Raise `max_file_store`.
- `could not be created` stops legacy trapd startup. Check the broker error
  for storage or permission problems.
- `configuration is managed elsewhere` means the collector verified that the
  existing stream covers its subjects and continued without resizing it.
- `keeps max_bytes=` means a syslog or legacy trap collector could not resize an
  existing unclaimed stream and left its previous limit in place. Check the
  reason on the same line, then check `SERVICERADAR_JS_EVENTS_MAX_BYTES`,
  `max_file_store`, or the collector's JetStream permissions.

Check free disk space again after a week of normal use.

# SNMP Collector (embedded in serviceradar-agent)

## Key Components

**Collector**: Handles SNMP polling for a single target device

Opens an SNMP session (one UDP socket) for each poll and closes it when the poll ends;
the sessions open at once across all targets are bounded, so the target count is not
limited by the host's ephemeral port range
Polls configured OIDs (GET) and walks configured subtrees (WALK)
On SNMPv2c/v3 targets, automatically prefers 64-bit IF-MIB `ifXTable` HC counters for
configured 32-bit interface counter OIDs when not already configured, preserving `oid_name`
while reporting the HC OID and `counter_width: 64`, and falling back to 32-bit with backoff
caching when unsupported
Best-effort polls `sysUpTime` and `ifCounterDiscontinuityTime` after successful fetches on
counter/delta targets to attach reset anchors (carrying raw ticks in point metadata) and
drop/re-baseline delta intervals on reset
Converts values based on data type
Supports scaling and delta calculations


**SNMPService**: Main service that manages collectors

Initializes collectors for each target; a target that fails to start is reported
unavailable with the reason while the other targets keep polling
Provides status information to the agent
Manages lifecycle (start/stop)


**Aggregator**: Handles data aggregation

Stores time-series data points until the agent drains them
Provides aggregation functions (avg, min, max)
Manages data retention: `max_points` bounds the points kept per series between drains;
buffers grow with the points actually held and are released on each drain

## Config

```json
{
  "enabled": true,
  "timeout": "5m",
  "logger": {
    "level": "info",
    "debug": false,
    "output": "stdout",
    "time_format": "",
    "otel": {
      "enabled": false,
      "endpoint": "",
      "headers": {},
      "service_name": "serviceradar-agent",
      "batch_timeout": "5s",
      "insecure": false
    }
  },
  "targets": [
    {
      "name": "switch1",
      "host": "192.168.1.1",
      "port": 161,
      "community": "public",
      "version": "v2c",
      "interval": "30s",
      "retries": 2,
      "max_points": 1000,
      "oids": [
        {
          "oid": ".1.3.6.1.2.1.2.2.1.10.1",
          "name": "ifInOctets_eth0",
          "type": "counter",
          "scale": 1.0,
          "delta": true
        },
        {
          "oid": ".1.3.6.1.2.1.2.2.1.16.1",
          "name": "ifOutOctets_eth0",
          "type": "counter",
          "scale": 1.0,
          "delta": true
        }
      ]
    }
  ]
}
```

### Walk Mode

An OID entry defaults to a single SNMP GET of a scalar or a known table
instance. If row indices are unknown or change between polls, walk the
subtree rooted at the configured OID.

```json
{
  "oid": ".1.3.6.1.4.1.14823.1.6.1.1.3.1.1.2",
  "name": "cppmServiceName",
  "type": "string",
  "mode": "walk",
  "max_rows": 500,
  "walk_timeout": "15s"
}
```

- **mode**: `get` (default, also used when omitted) or `walk`. Omitting the field
  keeps the exact behavior an existing config already has. Control-plane
  profiles send this as proto `SNMPOIDConfig.mode`; a walk configured only in
  the UI/DB does nothing until that field is compiled onto the agent.
- **max_rows**: caps the rows a single walk collects. Defaults to 5000.
- **walk_timeout**: wall-clock bound for a single walk. Defaults to 30s.

The walk uses GETBULK on v2c/v3 and GETNEXT on v1, which has no GETBULK PDU. When a
walk hits either bound it stops there and the rows collected so far are still
reported, with a warning naming the bound - a runaway table cannot stall the poll
loop.

The poller buffers each row as `<name>::index:<oid-suffix>`. The metric
envelope keeps the full instance OID in `metadata.oid` and the complete
suffix below the walk root in `metadata.oid_index`. GETs have no walk suffix.
Join parallel column walks by device, table and complete suffix. Drive 3
and pool 3 belong to different tables, and sensor rows 4.2 and 4.20 are distinct.

The agent sets `if_index` and `interface_uid` only when the full instance OID
identifies a known [IF-MIB](https://www.rfc-editor.org/rfc/rfc2863) ifTable
or ifXTable column with a single positive interface index. For example,
walking ifEntry preserves the suffix `10.7` for ifInOctets.7 while keeping
the series for interface 7. Other walked rows use the complete suffix
as the `oid_index` series tag.

Older agents put `index:<suffix>` in `interface_uid` for non-interface walks
and could assign an interface number from an unrelated GET. Upgrading starts
new series for affected metrics. Existing interface counters keep their series.
Use the OID and index in metadata to find older readings.

### Logger Configuration

The SNMP checker supports structured logging with optional OpenTelemetry integration:

- **level**: Log level (debug, info, warn, error) - defaults to "info"
- **debug**: Enable debug logging - defaults to false
- **output**: Log output destination (stdout, stderr) - defaults to "stdout"
- **time_format**: Custom timestamp format - uses RFC3339 if empty
- **otel**: OpenTelemetry configuration for log export

### OpenTelemetry Configuration

- **enabled**: Enable OTel log export - defaults to false
- **endpoint**: OTel collector endpoint (e.g., "localhost:4317")
- **headers**: Additional headers for authentication
- **service_name**: Service name for telemetry - defaults to "serviceradar-agent"
- **batch_timeout**: Batch timeout for log export - defaults to "5s"
- **insecure**: Use insecure connection - defaults to false

The logger configuration is optional. If not provided, the checker will use default settings with info-level logging to stdout.

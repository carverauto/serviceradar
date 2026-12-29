---
title: Syslog Ingest Guide
---

# Syslog Ingest Guide

ServiceRadar collects log events through `serviceradar-log-collector`, publishes
them to NATS JetStream, and stores them in the configured telemetry backend
(StarRocks or CNPG/Timescale). The collector applies the Zen rules to syslog
itself; see [Event Pipeline](#event-pipeline). Pair this quick guide with the
[Device Configuration Reference](./device-configuration.md#syslog-configuration)
and the [Kubernetes External Ingestion](./kubernetes-ingestion.md) guide when
onboarding new platforms.

## Provision the Gateway

1. Expose `serviceradar-log-collector` on UDP 514. In Kubernetes, prefer a shared Gateway API UDP listener plus `gatewayApi.syslog.enabled` when the cluster already has a shared Envoy Gateway. Use `logCollector.externalService.enabled` only when you need a dedicated LoadBalancer or NodePort.
2. Size the collector memory budget for bursts and monitor JetStream lag. Receiving a syslog message does not by itself establish durable storage.
3. Attach `site`, `account`, or other metadata using **Settings -> Integrations** so logs stay filterable in SRQL and dashboards.

### TCP Syslog

The `serviceradar-log-collector` deployment accepts syslog over **UDP 514** and, when `logCollector.tcpCollector.enabled` is true (the chart default), **TCP 514** in the same process as OTLP. Configure the TCP listener with:

```yaml
logCollector:
  tcpCollector:
    enabled: true
    listen: "0.0.0.0:514"   # TCP
    format: "auto"            # RFC3164, RFC5424, or ClearPass standard
    framing: "line"
```

For a custom TCP listen port, set the same numeric port in
`logCollector.tcpCollector.service.ports.syslog.targetPort`. Both internal
Service names then route to that listener. Set any enabled external TCP
Service's `targetPort` to the same port as well.

TCP syslog is line-framed by default. TCP and UDP share one Flowgger output
and the same [event pipeline](#event-pipeline). TCP provides transport delivery
and backpressure but does not acknowledge durable storage. UDP remains useful
for lightweight, fire-and-forget exporters.

Both protocols are available on `serviceradar-log-collector`. The previous
`serviceradar-log-collector-tcp` DNS name remains a compatibility Service that
selects only pods with the TCP listener; it has no Deployment of its own.
During an upgrade, keep existing TCP clients on that alias until all primary
Service endpoints run the new image.

For a dedicated external Service, enable `logCollector.externalService.enabled`
and choose UDP and TCP independently through `ports.syslog.enabled` and
`ports.syslogTcp.enabled`. The legacy
`logCollector.tcpCollector.externalService.enabled` setting enables TCP on this
same Service. Conflicting pinned load balancer addresses fail chart rendering.
Configure replicas and resources on `logCollector`; the former TCP workload's
replica, resource and stream-replica settings are ignored. Both transports use
`logs.normalized.syslog`; a different `tcpCollector.subject` is rejected.

Docker Compose maps one host port to both `514/udp` and `514/tcp` on
`log-collector`. Point senders at the published host port shown by
`docker compose port log-collector 514`.

Standalone Flowgger configurations can retain `[input]`
and add a TCP listener using `[[inputs]]`, sharing the existing `[output]`.

Example Kubernetes Gateway API values:

```yaml
gatewayApi:
  enabled: true
  mode: attach
  syslog:
    enabled: true
    parentRefs:
      - group: gateway.networking.k8s.io
        kind: Gateway
        name: serviceradar-shared-gateway
        namespace: serviceradar-system
        sectionName: syslog-udp
```

Network devices should send syslog to `<SYSLOG_GATEWAY_ADDRESS>:514/UDP`. Keep the actual address in private operations material. NetFlow and sFlow stay on the flow collector address; see [Kubernetes External Ingestion](./kubernetes-ingestion.md#address-model).

## Forward Docker container logs

Docker's [syslog logging driver](https://docs.docker.com/engine/logging/drivers/syslog/)
can send a container's stdout and stderr to the existing log collector.
Docker Engine opens the connection. Use an address it can reach, even when
the application and the collector share a Compose network.

Start the collector first. In the ServiceRadar Compose project, run
`docker compose port log-collector 514` to check the published TCP port.
This example assumes Docker Engine and the collector run on the same Linux
host with the default port. For another host or port, adjust `syslog-address`.
Use plain TCP only on a trusted network.

Save this disposable service as `syslog-probe.yaml`.

```yaml
name: syslog-probe
services:
  probe:
    image: busybox:1.37
    command: ["sh", "-c", "echo sr-docker-probe-stdout && echo sr-docker-probe-stderr >&2"]
    logging:
      driver: syslog
      options:
        syslog-address: "tcp://127.0.0.1:514"
        syslog-format: "rfc5424micro"
        tag: "{{.Name}}"
```

Run `docker compose -p syslog-probe -f syslog-probe.yaml run --rm -T probe` and
search in SRQL. Using `-p syslog-probe` keeps the probe in its own Compose
project, and `-T` keeps stdout and stderr separate.

```srql
in:logs body:%sr-docker-probe-% time:last_1h
```

Look for both probe lines from this run. With the built-in mapping, the
[container name](https://docs.docker.com/engine/logging/log_tags/) becomes
`service_name`. The source IP belongs to the sender the collector sees,
which can be the Docker host.

Keep application services in their own Compose project rather than adding
them to ServiceRadar's Compose project. Copy the `logging` block to each
application service you want to monitor and recreate those containers to
apply it. Leave the collector's own logging unchanged to avoid feeding its
output back into itself. If the container fails to start, check TCP
reachability from the Docker host.

## Configure Devices

- Prefer TCP or TLS transports where supported (see [TCP Syslog](#tcp-syslog)). The log-collector's flowgger input supports `udp`, `tcp`, and `tls`; it does not support RELP. When restricted to UDP, enforce ACLs and use an out-of-band management network.
- UDP zlib and gzip payloads are decompressed before parsing. The expanded record must be at most five times the maximum UDP packet size (65,527 bytes, so 327,635 bytes). Larger expansions are dropped; records at or under that cap are accepted.
- For RFC 3164 and ClearPass standard messages without a time zone, see "RFC3164 sender time zones" in the Helm chart README for Helm and Compose settings, daylight saving rules, and receive-time fallback.
- Leverage structured data fields (RFC 5424) for network appliances that support it; ServiceRadar stores them as JSON for easier filtering.

## Accepted Formats

The default collector input format is `auto`. It tries RFC 5424, RFC 3164, and
the ClearPass standard header format for each message. ClearPass standard
messages use a full year and comma-separated milliseconds, for example
`2020-01-01 00:00:00,000 192.0.2.34 CPPM_Session_Detail ...`.

CEF, LEEF, and other opaque payloads are accepted and retained as the log body
even when ServiceRadar does not yet extract their vendor-specific fields. A
message that does not match a known header is still published with its raw
body, receive timestamp, and fallback metadata so ingestion does not silently
drop it. Explicit `rfc3164` or `rfc5424` modes remain strict and are useful
when a sender is known to emit only one format.

For ClearPass and RADIUS integrations, select RFC 5424 when available. The
ClearPass standard format is also supported when that is the format required by
the deployment.

## Source IP Preservation

For network transports, `source_ip` is the address observed by the collector.
The log detail view displays it as **Source IP**, SRQL can filter it with
`source_ip:"192.0.2.25"`, and the original Flowgger `_remote_addr` value is
also retained in the log attributes for troubleshooting. That field is the
transport peer address. A `remote_addr` entry in RFC 5424 structured data, or a
configured `_remote_addr` field, cannot replace it, and the collector omits the field
when it has no transport address. If a Kubernetes
load balancer or Gateway performs source NAT, the observed value may be the
load balancer or Gateway address rather than the device address. Preserve the
source address at the load balancer and Gateway layer when you need to
identify devices by IP.

Syslog normalization keeps the sender hostname in `resource_attributes["host.name"]`
even when the RFC 5424 application name supplies `service_name`. It preserves
an existing nonblank `host.name`. Otherwise it tries `host` first, then
`hostname`, skipping blank values, `-`, and `unknown`. This lets the
[SRQL device filter](./srql-language-reference.md#logs) find a sender behind NAT.

## Event Pipeline

1. `serviceradar-log-collector` accepts syslog over UDP 514 and optional TCP 514 in one process. It follows the Zen ruleset core publishes, applies it to each message, and publishes normalized OTLP batches to the NATS JetStream stream named `events` on the `logs.normalized.syslog` subject.
2. The Rust `telemetry-writer` consumes that stream and persists the records without
   running the rules again.
3. Before the first ruleset arrives, the collector applies the built-in
   mapping. The wire format and subject stay the same. `Sr-Log-Schema` is
   `otlp-normalized-v1`. `Sr-Ruleset-Id` identifies the active bundle,
   even when rule evaluation fails and the collector uses the built-in mapping.
   A ruleset change closes the previous batch.

`logs.syslog` is the rule lookup key. The collector cannot publish to that
subject. The broker grants its identity `logs.normalized.syslog`, and the
writer rejects records on the retired subject.

For a collector at an edge site, see
[Size Edge Storage for Outages](./edge-outage-sizing.md) for how long the site can
keep messages while it is disconnected.

## Zen Rules

The default decision group for syslog chains two GoRules/zen flows that focus on Ubiquiti-style events:

- `strip_full_message` removes the duplicated `full_message` field that UniFi devices emit so only the structured payload remains.
- `cef_severity` inspects the CEF header segment and maps the embedded numeric severity into the ServiceRadar priority scale (`Low`, `Medium`, `High`, `Very High`, or `Unknown`).

A rule removes top-level fields by returning their names as an array in `serviceradar_remove_fields`, as `strip_full_message` does. Setting a top-level field to `null` does not remove it. The instruction is not stored, and a record that arrives with that field cannot use it to remove anything.

You can inspect the bundled JSON definitions under
`elixir/serviceradar_core/priv/zen/rules/`. See the
[Rule Builder](./rule-builder.md) guide for the UI used to manage rule
templates.

## Managing Rules

- Use **Settings -> Events** to manage rule templates for syslog.
- In normal operation, rule distribution is handled by the control plane. You
  should not need to write NATS keys by hand.

## Parsing and Routing

- Core publishes rule bundles to the NATS rule bucket. The collector applies
  the active bundle before encoding OTLP. New rules apply to future messages.
- Route noisy facilities (e.g., `local7.debug`) to lower retention tiers by
  adjusting ingestion mappings or by downsampling in CNPG (see the
  [CNPG monitoring guide](./cnpg-monitoring.md) for helper queries).
- Convert critical events into alerts through the Core API; use the Rule Builder UI to promote and route events (see [Rule Builder](./rule-builder.md)).

## Verification Checklist

- If running in Kubernetes, confirm throughput via `kubectl logs deploy/serviceradar-log-collector -n <namespace> --since=10m`.
- If using Gateway API, confirm the route is accepted with `kubectl describe udproute -n <namespace> serviceradar-syslog`.
- Query `logs` in the active telemetry backend (StarRocks when enabled,
  otherwise CNPG) and filter on `source = 'syslog'`.

  ```sql
  SELECT timestamp, body
  FROM logs
  WHERE source = 'syslog'
  ORDER BY timestamp DESC
  LIMIT 20;
  ```
- Verify the collector-observed address with `SELECT timestamp, source_ip, body FROM logs WHERE source = 'syslog' ORDER BY timestamp DESC LIMIT 20;`.
- Cross-link syslog and SNMP data in dashboards to highlight correlation during incidents.

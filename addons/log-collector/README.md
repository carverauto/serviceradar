# Unified Log Collector Add-on

Unified edge log collector for ServiceRadar combining Flowgger syslog ingestion
and OpenTelemetry gRPC/HTTP ingestion, packaged as a native `agent-sidecar`
add-on (`log-collector:v1`). It is delivered, configured, health-checked, and
upgraded through `serviceradar-agent` and **Settings > Agents > Add-ons**.

- Runtime wrapper: `rust/log-collector-addon` (binary `serviceradar-log-collector-addon`)
- Collector library: `rust/log-collector` (`serviceradar-log-collector`)
- Configuration schema: [`config.schema.json`](config.schema.json)

## Example configuration

```json
{
  "flowgger": {
    "enabled": true,
    "config_file": "/etc/serviceradar/flowgger.toml"
  },
  "otel": {
    "enabled": true,
    "config_file": "/etc/serviceradar/otel.toml"
  },
  "health": {
    "listen_addr": "127.0.0.1:50044"
  },
  "nats": {
    "url": "tls://nats.example.test:4222",
    "domain": "edge",
    "tls_first": false,
    "tls": {
      "ca_file": "/etc/serviceradar/edge/nats-ca.pem",
      "cert_file": "/etc/serviceradar/edge/nats-client.pem",
      "key_file": "/etc/serviceradar/edge/nats-client-key.pem"
    }
  },
  "rules": {
    "stream_name": "events",
    "subject": "logs.syslog",
    "bucket": "serviceradar-zen-rules"
  }
}
```

## Dual-mode NATS mTLS

`nats.tls` strictly enforces either:

- File-path mode: all three of `ca_file`, `cert_file`, and `key_file`.
- Inline-PEM mode: all three of `ca_pem`, `cert_pem`, and `key_pem`,
  materialized verbatim to mode-`0600` temporary files in a private directory
  deleted when the runtime stops or is reconfigured.

Mixed or partial TLS modes and `nats.url` values with embedded userinfo are
rejected before stopping any running collector.

## Lifecycle and health

- Before any configuration is accepted, `Health()` returns `Degraded`
  (`awaiting configuration`, `details.state = "unconfigured"`).
- Incoming configuration is parsed, materialized, and validated before the
  previous runtime is stopped so an invalid update cannot interrupt log
  collection.
- Re-applying semantically equivalent configuration (ignoring JSON key order and
  the agent-injected `_serviceradar` envelope) while healthy is an idempotent
  no-op.
- While running, `Health()` reports `Healthy` with `state = "running"`,
  `flowgger_enabled`, `otel_enabled`, `rules_enabled`, `health_listen_addr`, and
  `config_hash` in `details`. If the collector exits, `Health()` reports
  `Degraded` with `state = "failed"` and zero secret values.
- `Shutdown()` signals graceful shutdown, stops the gRPC health server and
  async OTEL/rules tasks, and waits up to 10 seconds for the runtime thread to
  exit.

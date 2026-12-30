# Flow Collector Add-on

Edge NetFlow, sFlow, and IPFIX collector for ServiceRadar, packaged as a
native `agent-sidecar` add-on (`flow-collector:v1`). It is delivered,
configured, health-checked, and upgraded through `serviceradar-agent` and
**Settings > Agents > Add-ons**.

- Runtime wrapper: `rust/flow-collector-addon` (binary `serviceradar-flow-collector-addon`)
- Collector library: `rust/flow-collector` (`serviceradar-flow-collector`)
- Configuration schema: [`config.schema.json`](config.schema.json)

## Example configuration

```json
{
  "nats": {
    "url": "tls://nats.example.test:4222",
    "domain": "edge",
    "tls": {
      "ca_file": "/etc/serviceradar/edge/nats-ca.pem",
      "cert_file": "/etc/serviceradar/edge/nats-client.pem",
      "key_file": "/etc/serviceradar/edge/nats-client-key.pem"
    }
  },
  "stream_name": "flows",
  "partition": "default",
  "channel_size": 10000,
  "batch_size": 100,
  "publish_timeout_ms": 5000,
  "listeners": [
    {
      "protocol": "sflow",
      "listen_addr": "192.0.2.10:6343",
      "subject": "flows.raw.sflow"
    },
    {
      "protocol": "netflow",
      "listen_addr": "192.0.2.10:2055",
      "subject": "flows.raw.netflow",
      "allow_unauthenticated_templates": false
    }
  ]
}
```

## Dual-mode NATS mTLS

Supply either:

- File paths: `nats.tls.ca_file`, `nats.tls.cert_file`, and `nats.tls.key_file`
- Inline PEMs: `nats.tls.ca_pem`, `nats.tls.cert_pem`, and `nats.tls.key_pem`

Mixing file paths with inline PEM fields or omitting any member of a trio is
rejected before stopping the running collector. Inline PEMs are written to a
private temporary directory with `0600` permissions and deleted when the
runtime stops or is reconfigured.

## Lifecycle and health

- Before any configuration is accepted (or after shutdown), `Health()` returns
  `Degraded` with `details.state = "unconfigured"` (`awaiting configuration`).
- Incoming configuration is parsed, materialized, and validated before the
  previous collector is stopped so an invalid update cannot interrupt ingestion.
- Re-applying canonically identical JSON (ignoring key order and the
  agent-injected `_serviceradar` envelope) while running is an idempotent no-op.
- While running, `Health()` reports `Healthy` with `details.state = "running"`,
  `stream_name`, `partition`, `listeners`, and `config_hash` (never secrets).
- If the collector exits unexpectedly, `Health()` reports `Degraded` with
  `details.state = "failed"` and the exit error.
- `Shutdown()` signals graceful shutdown, stops listeners, drains forwarders
  and the publisher within a bounded timeout, and removes ephemeral TLS files.

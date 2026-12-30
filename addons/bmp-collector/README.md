# BMP Collector Add-on

Edge BGP Monitoring Protocol (RFC 7854) collector for ServiceRadar, packaged as
a native `agent-sidecar` add-on (`bmp-collector:v1`). It is delivered,
configured, health-checked, and upgraded through `serviceradar-agent` and
**Settings > Agents > Add-ons**.

- Runtime wrapper: `rust/bmp-collector-addon` (binary `serviceradar-bmp-collector-addon`)
- Collector library: `rust/bmp-collector` (`serviceradar-bmp-collector`)
- Configuration schema: [`config.schema.json`](config.schema.json)

## Example configuration

```json
{
  "listen_addr": "192.0.2.10:11019",
  "metrics_addr": "127.0.0.1:9092",
  "max_connections": 16,
  "nats": {
    "url": "tls://nats.example.test:4222",
    "domain": "edge",
    "tls_required": true,
    "tls_first": false,
    "tls": {
      "ca_file": "/etc/serviceradar/edge/nats-ca.pem",
      "cert_file": "/etc/serviceradar/edge/nats-client.pem",
      "key_file": "/etc/serviceradar/edge/nats-client-key.pem"
    }
  },
  "stream": {
    "name": "ARANCINI_CAUSAL",
    "subject_prefix": "arancini.updates",
    "peers_subject_prefix": "arancini.peers",
    "routers_subject_prefix": "arancini.routers",
    "replicas": 1,
    "discard_policy": "new"
  },
  "publish": {
    "messages_per_second": 1000,
    "bytes_per_second": 4194304,
    "timeout_ms": 5000
  }
}
```

## Inline TLS material

`nats.tls` accepts either host-enrolled file paths (`ca_file`, `cert_file`,
`key_file`) or control-plane injected inline PEM fields (`ca_pem`, `cert_pem`,
`key_pem`). Mixing file paths and inline PEM fields, or supplying only one half
of a client certificate/key pair, is rejected during configuration validation.
Inline PEM values are materialized into a private temporary directory with
`0600` permissions and deleted when the runtime stops or is reconfigured.

## Lifecycle and health

- Before any configuration is accepted, `Health()` returns `Degraded`
  (`awaiting configuration`, `details.state = "unconfigured"`).
- Incoming configuration is parsed, materialized, and validated before the
  previous collector stops so an invalid update never interrupts active BMP
  sessions.
- Re-applying semantically identical JSON (canonical SHA-256) while running is
  an idempotent no-op.
- While running, `Health()` returns `Healthy` with `details.state = "running"`,
  `listen_addr`, `metrics_addr`, `stream_name`, `subject_prefix`, and
  `config_hash` (never NATS URLs, creds, or TLS material).
- If the collector exits, `Health()` returns `Degraded` with
  `details.state = "failed"` and the exit diagnostic.
- `Shutdown()` signals graceful shutdown to the BMP listener, active sessions,
  and metrics server, waiting up to 10 seconds before aborting stragglers.

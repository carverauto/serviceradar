# gNMI Streaming Telemetry Collector Add-on

Edge OpenConfig gNMI streaming telemetry collector for ServiceRadar, packaged
as a native `agent-sidecar` add-on (`gnmi-collector:v1`). It is delivered,
configured, health-checked, and upgraded through `serviceradar-agent` and
**Settings > Agents > Add-ons**.

- Runtime wrapper: `rust/gnmi-addon` (binary `serviceradar-gnmi-addon`)
- Collector library: `rust/gnmi-collector` (`serviceradar-gnmi-collector`)
- Configuration schema: [`config.schema.json`](config.schema.json)

## Example configuration

```json
{
  "pool_id": "pool-edge-01",
  "replica_id": "edge-switch-01",
  "partition": "default",
  "workers": 2,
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
  "batch": {
    "max_points": 256,
    "max_bytes": 262144,
    "max_age_ms": 100
  }
}
```

## Inline TLS material

When the control plane injects `nats.tls.ca_pem`, `nats.tls.cert_pem`, or
`nats.tls.key_pem`, `serviceradar-gnmi-addon` materializes those values into a
private temporary directory with `0600` file permissions and removes them when
the runtime stops or is reconfigured. `cert_pem` and `key_pem` must be supplied
together. Inline PEM fields take precedence over `*_file` paths.

## Lifecycle and health

- Before any configuration is accepted, `Health()` returns `Degraded`
  (`awaiting configuration`).
- Incoming configuration is parsed, materialized, and validated before the
  previous daemon is stopped so an invalid update cannot interrupt collection.
- Re-applying identical configuration bytes while the daemon is healthy is an
  idempotent no-op.
- While running, `Health()` reports `Healthy` with `pool_id`, `replica_id`,
  `workers`, and `config_hash` in `details`. If the daemon exits, `Health()`
  reports `Degraded` with the exit error.
- `Shutdown()` signals graceful shutdown and waits up to the configured drain
  timeout plus a 5-second grace period for fenced lease release.

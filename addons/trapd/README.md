# SNMP Trap Receiver Add-on

Edge SNMP trap and inform receiver for ServiceRadar, packaged as a native
`agent-sidecar` add-on (`trapd:v1`). It is delivered, configured,
health-checked, and upgraded through `serviceradar-agent` and
**Settings > Agents > Add-ons**.

- Runtime wrapper: `rust/trapd-addon` (binary `serviceradar-trapd-addon`)
- Receiver library: `rust/trapd` (`serviceradar-trapd`)
- Configuration schema: [`config.schema.json`](config.schema.json)

## Example configuration

```json
{
  "listen_addr": "192.0.2.10:1162",
  "partition": "default",
  "instance_id": "trapd-edge-01",
  "workers": 1,
  "publish_timeout_ms": 5000,
  "metrics_interval_secs": 30,
  "nats": {
    "url": "tls://nats.example.test:4222",
    "stream": "SNMP_TRAPS",
    "domain": "edge",
    "tls": {
      "ca_file": "/etc/serviceradar/edge/nats-ca.pem",
      "cert_file": "/etc/serviceradar/edge/nats-client.pem",
      "key_file": "/etc/serviceradar/edge/nats-client-key.pem"
    }
  }
}
```

## Dual NATS mTLS

`nats.tls` requires either:

- **File-path mode**: all three of `ca_file`, `cert_file`, and `key_file`, or
- **Inline PEM mode**: all three of `ca_pem`, `cert_pem`, and `key_pem`.

Mixed or partial combinations are rejected before stopping any running
receiver. Inline PEM values are written verbatim (exact bytes preserved) into a
private temporary directory with `0600` permissions and removed automatically
when the runtime stops or is reconfigured.

## Lifecycle and health

- Before any configuration is accepted, `Health()` returns `Degraded`
  (`awaiting configuration`).
- Incoming configuration is parsed, materialized, and validated before the
  previous receiver is stopped so an invalid update cannot drop trap ingestion.
- Re-applying canonically identical configuration (ignoring key order,
  whitespace, and the agent-injected `_serviceradar` envelope) while the
  receiver is running is an idempotent no-op.
- While running, `Health()` reports `Healthy` with `listen_addr`, `partition`,
  `nats_stream`, `instance_id`, and `config_hash` in `details` (no URLs or
  secrets). If the receiver exits, `Health()` reports `Degraded` with the exit
  error.
- `Shutdown()` signals graceful shutdown to the UDP receiver, JetStream
  publisher, metrics reporter, optional MIB watcher, and optional gRPC server
  and waits up to `publish_timeout_ms` plus a 5-second grace period.

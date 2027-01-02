# Asterisk Monitoring WASM Plugin

TinyGo WASI plugin for monitoring Asterisk PBX signaling and HTTP endpoints via
host-mediated transports in the ServiceRadar agent sandbox.

## Supported Checks

- `sip_wss` (default): Host-mediated TLS WebSocket (`wss://<host>:<wss_port><wss_path>`,
  subprotocol `sip`) carrying an RFC 3261 `SIP OPTIONS` probe with optional RFC 2617/7616
  MD5 Digest challenge-response (`401`/`407`).
- `sip_tcp`: Host-mediated cleartext TCP (`<host>:<sip_port>`) carrying `SIP OPTIONS` with optional
  MD5 Digest authentication.
- `ari` (optional): Host-mediated HTTP `GET` against `<ari_base_url>/ari/asterisk/info`
  and `/ari/endpoints` using Basic auth to report Asterisk version and endpoint availability.
- `prometheus` (optional): Host-mediated HTTP `GET` against `<prometheus_url>` counting
  exported samples. The result also reports the sums of finite
  `asterisk_channels_count` and `asterisk_endpoints_count` samples when present.

The SIP `From` URI uses the trimmed `username` when it contains only ASCII
letters, digits, or `._-+`. Missing or invalid names fall back to `serviceradar`.

Checks run in order and share one timeout. The overall status is the worst
individual status. An ARI or Prometheus HTTP 403 or 503 is critical unless at
least one SIP check is OK after latency thresholds apply. In that case the
HTTP check starts at warning and can still reach critical on latency.

## Example Configuration

```json
{
  "host": "pbx01.example.com",
  "checks": ["sip_wss", "ari"],
  "wss_port": 8089,
  "wss_path": "/ws",
  "ari_base_url": "https://pbx01.example.com:8089",
  "username": "probe",
  "password_secret_ref": "credentialref:network-credential-secret:01950000-0000-7000-8000-000000000001",
  "ari_username": "ari-ro",
  "ari_password_secret_ref": "credentialref:network-credential-secret:01950000-0000-7000-8000-000000000002",
  "timeout_ms": 8000,
  "warn_ms": 250,
  "crit_ms": 1000
}
```

Replace the example references with credentials from ServiceRadar's credential
inventory. Configure `ari_username` and `ari_password_secret_ref` explicitly
when ARI requires authentication; ARI does not inherit SIP credentials.
Use HTTPS for Basic authentication. For private CAs, add the CA to the agent's
trust store. The lab option `insecure_skip_verify` disables certificate
verification for all WSS and HTTPS probes in the assignment.

See the [configuration schema](config.schema.json) for defaults and accepted
values. Custom HTTP URLs require an explicit port. Check the destination
against the [manifest permissions](plugin.yaml) before scheduling.

## Emitted Telemetry (`serviceradar.metric.v1`)

- `asterisk.probe.up` (`1`/`0`, attribute `check`)
- `asterisk.sip.rtt_ms` (`ms`, attributes `check`, `transport`, `status_code`; only when a SIP status is available)
- `asterisk.ari.endpoints_total` (`1`, attribute `check`; when ARI `/endpoints` succeeds)
- `asterisk.ari.endpoints_online` (`1`, attribute `check`; when ARI `/endpoints` succeeds)

## Build and Tests

Run these commands from the repository root.

```sh
bazel build --config=remote //build/wasm_plugins:asterisk_bundle
bazel test --config=remote //go/cmd/wasm-plugins/asterisk:asterisk_test //build/wasm_plugins:plugin_runtime_test
```

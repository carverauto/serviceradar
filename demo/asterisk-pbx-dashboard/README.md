# Asterisk PBX Monitoring SDK Dashboard

ServiceRadar SDK dashboard source package (`io.serviceradar.asterisk-pbx-dashboard`,
`version: "0.1.0"`, `dashboard-browser-module-v1`).

Visualizes telemetry emitted by the `asterisk` Wasm plugin (`plugin:asterisk`,
`service_name: "asterisk"`, `service_type: "pbx"`):

- `asterisk.probe.up` (check: `sip_wss`, `sip_tcp`, `ari`, `prometheus`)
- `asterisk.sip.rtt_ms` (check, transport, status_code)
- `asterisk.ari.endpoints_total`
- `asterisk.ari.endpoints_online`

All sample data in `sample-frames.json` is synthetic RFC 5737 test data.

## Local Development

```bash
sfw npm install
npm run dev
npm run validate
npm run build
```

After running `npm run build`, `dist/manifest.json` and `dist/renderer.js` are
copied into `elixir/serviceradar_core/priv/solution_packs/asterisk-pbx-monitoring/dashboard_packages/asterisk-pbx/`
and the pack `manifest.json` SHA-256 `files` table is refreshed.

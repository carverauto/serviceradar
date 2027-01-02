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

`npm run build` invokes `serviceradar-cli dashboard build`, which writes
`dist/manifest.json` (with the updated `renderer.sha256` digest) and
`dist/renderer.js` only. It does not copy files into the Solution Pack or update
the pack manifest.

## Syncing the Built Bundle into the Solution Pack

After `npm run build`, copy the built dashboard bundle into the pack directory,
then refresh the pack `manifest.json` SHA-256 `files` table and validate the
pack using the repository CLI (`js/cli`, which supports `resources.dashboard_packages`):

```bash
PACK_DIR=../../elixir/serviceradar_core/priv/solution_packs/asterisk-pbx-monitoring
cp dist/manifest.json dist/renderer.js "$PACK_DIR/dashboard_packages/asterisk-pbx/"
(cd ../../js/cli && npm run build)
node ../../js/cli/bin/serviceradar-cli.js pack build "$PACK_DIR" --refresh-files -o dist/asterisk-pbx-monitoring.srpack
node ../../js/cli/bin/serviceradar-cli.js pack validate "$PACK_DIR"
```

Confirm `dashboard_packages/asterisk-pbx/manifest.json` (`renderer.sha256`) and
the pack `manifest.json` (`files["dashboard_packages/asterisk-pbx/manifest.json"]`
and `files["dashboard_packages/asterisk-pbx/renderer.js"]`) are updated together
before committing.

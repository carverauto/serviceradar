# DSM package discovery preview

This is a compatibility preview for [#8111](https://github.com/carverauto/serviceradar/issues/8111).
The host adapter and TinyGo guest run together in an isolated test. There
is no production grant issuer, manifest capability approval, inventory
consumer or release target yet. Do not upload this bundle to a server.

## Verify the preview

```sh
bazel test --config=remote -c opt //build/wasm_plugins:synology_packages_test
```

The test assembles the canonical ZIP, signs it with a disposable test key
using the upload signature tool, verifies the signature and runs the
compiled module against a synthetic HTTPS server. No DSM account or
registry is needed. Production signing and publication require the verified
WASM release workflow.

## Contract under review

- A dedicated guest receives three `env` imports. The host owns the origin, trust
  roots, agent, canonical device and credential rule. The guest cannot
  select an HTTP method, CGI operation, destination or request body.
- The adapter requires an expiring v2 credential broker grant of type
  `synology_packages.v1` for the `synology-packages` plugin and
  `package_discovery` purpose. The grant must match the binding, allow
  only HTTPS POST to the exact host, port and `/webapi/entry.cgi`, and
  name the closed `synology_packages.v1` trusted rewrite handler.
  The adapter never accepts a generic credential injection.
- `dsm_package_list` first verifies advertised API paths and versions,
  then resolves a short-lived credential through the broker. The host
  performs Auth v6 login, Core.Package v2 list with the status field,
  and Auth v6 logout. It rejects redirects, DSM errors even on HTTP 200,
  unconfirmed logout and response bodies larger than 2 MiB.
  There is no fallback operation, retry with elevated access or TLS bypass.
- The host requires a single list of 1 to 256 packages with unique IDs
  and a `total` matching the row count. A missing or null `total` fails
  collection. The guest maps `stop` to `stopped` and preserves `running`
  and `start_failed` as lifecycle states. Unknown or
  missing state remains unknown. Unsupported version strings are omitted.
- `emit_inventory_batch` accepts one typed list for that read. The host
  checks every item against its projection before stamping the device,
  source, collection ID, observation time and single-page boundary on
  `serviceradar.service_observation.v1`. Identity is the device, source
  and stable service ID. A final page with `visible_only` coverage **never**
  proves absence, deletion, recovery or availability.
- The admission callback must succeed before `submit_result` reports
  successful collection. That compact status contains no inventory.
  A stopped package is independent of an application reachability check.

## Activation gates

Use the [approved design](../../../../openspec/changes/add-synology-service-monitoring/design.md)
and [evidence criteria](../../../../openspec/changes/add-synology-service-monitoring/evidence.md).
Verify remote HTTPS with a restricted account and independent service
checks before approving production use. Bind the credential rule to a
reviewed provider descriptor and host assignment, admit typed observations
durably through the existing agent spool and JetStream, and validate
revocation, freshness and device identity in the consumer.

Keep the preview disabled until grant approval and
authorized API and CLI controls are in place. Enable scheduled
and on-demand collection only with an explicit authorized selection.
Keep SNMP health and endpoint checks independent of DSM discovery.

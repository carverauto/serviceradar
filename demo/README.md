# ServiceRadar showcase demos

Self-running demos: Wasm plugins that simulate fleets (Wi-Fi, drones, PLCs),
inject faults on a timer or on demand, and feed the normal pipeline, plus
dashboard packages that read the result back through SRQL. The plan, the
requirements and the task list are in
`openspec/changes/add-showcase-demo-portfolio/`.

Nothing here ships with the product. Every target under `//demo` is visible
only inside `//demo`, and `//demo/fence:fence_test` checks that the product's
plugin inventory and Helm chart never name a demo artifact.

## Layout

| Path | What it is |
| --- | --- |
| `simkit/` | Deterministic simulation library shared by every demo plugin |
| `simkit/guard/` | Fails on publicly routable IPs and public DNS names in emitted records |
| `simkit/sourcetest/` | The contract every plugin `Source` + `Normalizer` must pass |
| `simkit/fixture/` | Renders simulator output as dashboard harness frames |
| `simkit/examples/sample/` | The smallest complete pack; the template for real ones |
| `simkit/internal/tinygocheck/` | Proves `simkit` compiles for wasip1 with the plugin toolchain |
| `pluginkit/` | Maps a `simkit.Batch` onto SDK calls: device discovery and OCSF fault events in the result, metric batches through `emit_telemetry` |
| `defs.bzl` | `demo_wasm_plugin` (TinyGo build + bundle) and `demo_publish` (signed publish) |
| `tools/demopublish/` | The publisher behind every `:publish` target |
| `pluginkit/rulecheck/` | Evaluates a manifest's event alert rules the way the alert engine does, for tests |
| `go.work`, `vendor/` | The demo Go workspace and its vendored external modules (the released SDK) |
| `hello-sim/` | The smallest demo plugin: the sample pack end to end, build to publish |
| `backbone-capacity-and-noc/` | NOC wallboard for traffic accounts, overages, and interface capacity |
| `datacenter-power-netmap/` | Power distribution map using topology edges and recent meter readings |
| `fibre-optical-access-map/` | Fibre access map using device locations and optical receive power in dBm |
| `fence/` | The product fence test |

These three standalone Dashboard SDK packages include synthetic frames in
each package's `fixtures/synthetic.json`. Run `sfw npm run dev` from the package
directory after installing its dependencies to start the SDK development server.

## How a demo plugin is put together

- **State is derived, not stored.** Plugin runs share nothing, so every value
  is a function of the pack seed, the asset and the time. Each run owns the
  window `(now - interval, now]`: it back-fills fine-grained samples on a grid
  inside that window (`Window.Grid`), emits inventory only when a slow cadence
  boundary falls inside it (`CadenceDue`), and emits the fault openings and
  resolvings that happen inside it (`Schedule.Transitions`). Consecutive runs
  therefore emit every sample and event exactly once, and restarts change
  nothing.
- **Faults** are declared per pack (`FaultSpec`): a period, phase, duration,
  seeded jitter, target selectors and metric overlays. `Schedule.CoverageGaps`
  checks a pack keeps an incident active or starting within ten minutes;
  every pack runs it over a simulated week. Presenter-injected faults arrive
  as `Override`s; `CheckInjection` rejects ones that would overlap another
  fault of the same kind on the same target, and scheduled faults are never
  suppressed.
- **Source boundary.** A plugin's `Source` produces device-native
  `Observation`s; its `Normalizer` maps them to product contracts (`Batch`:
  devices, metrics, events). The simulator is one `Source`. A customer
  deployment writes a real one against the same `sourcetest` contract and
  keeps the normalizer and the dashboard.
- **Addresses** must be private, documentation-range or non-public names, so
  demo sweeps and probes never reach the internet. Real vendor OUIs and real
  public places are fine.

## Commands

```
bazel test --config=remote //demo/...
bazel run --config=remote //demo/simkit/examples/sample:update_fixtures
```

The second regenerates the committed harness fixtures from the simulator after
a change; the `fixtures_drift_*_test` targets fail until it is run.

## Building and publishing a demo plugin

A demo plugin is a TinyGo module in the demo Go workspace (`go.work`). Its
`go.mod` pins the released `serviceradar-sdk-go` tag and `go.sum` records the
checksum, as for first-party plugins. External modules are vendored once for
the workspace in `vendor/`, so the Wasm build runs with `-mod=vendor` and needs
no network; `simkit` and `pluginkit` resolve from their directories and are
never copied. `demo_wasm_plugin` builds it with the
first-party TinyGo toolchain and bundles it; `demo_publish` declares the run
target. Fault events carry `log_name: demo.fault` and the attributes
`asset_id`, `demo.fault.state` (`open`/`resolved`), `demo.fault.kind` and
`demo.fault.id`; a plugin's `alert_rules` match on those, and its tests prove
it with `pluginkit/rulecheck`.

Publishing signs the bundle with the demo-only upload key, stages, uploads and
approves the package, enables the alert rules it proposes (the platform creates
them disabled), assigns it to an agent, and publishes the dashboard when the
demo has one. Every step checks current state first, so re-running with
unchanged artifacts changes nothing; a changed plugin needs a new `version` in
`plugin.yaml`. Secrets come from the environment at run time only:

```
SERVICERADAR_INSTANCE=https://<instance> \
SERVICERADAR_TOKEN=<operator token> \
PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY_FILE=~/.serviceradar/demo-plugin-signing/serviceradar-demo-v1.key \
PLUGIN_UPLOAD_SIGNING_KEY_ID=serviceradar-demo-v1 \
bazel run --config=remote --platforms=@io_bazel_rules_go//go/toolchain:darwin_arm64 \
  //demo/hello-sim:publish -- --agent-uid <agent uid> [--params-file params.json] [--interval 60]
```

`--platforms` builds the (pure Go) publisher for the Mac running it while RBE
still does the work; drop it on Linux. Pass `--dry-run` to build, sign and stop
before contacting the instance. `demo`'s values trust the key id
`serviceradar-demo-v1` and nothing else does.

## Updating the SDK

Every demo module pins the same SDK tag. To move to a new release, from
`demo/`:

```
export GOPRIVATE='github.com/carverauto/*' GONOSUMDB='github.com/carverauto/*'
for m in pluginkit hello-sim; do (cd $m && go get github.com/carverauto/serviceradar-sdk-go/v2@<tag>); done
go work vendor
```

A new demo module is added to `go.work`'s `use` list, then `go work vendor`
is re-run. Commit the `go.mod`/`go.sum` changes and `vendor/` together and
never edit vendored files by hand; a build with a stale `vendor/` fails.

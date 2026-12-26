# `@carverauto/serviceradar-cli`

The ServiceRadar developer CLI. Lives inside the ServiceRadar monorepo at
`~/src/serviceradar/js/cli/` and ships independently to npm as
`@carverauto/serviceradar-cli`. Companion to `@carverauto/serviceradar-dashboard-sdk` (the runtime
React/JS surface customer dashboards depend on).

## Subcommand groups

```text
serviceradar-cli auth      <login|status|logout>
serviceradar-cli dashboard <init|build|dev|validate|manifest|publish|import|list|status>
serviceradar-cli devices   <template|import>
serviceradar-cli pack      <validate|build|keygen|sign|verify|index>
serviceradar-cli plugin    <init|validate|publish|status|assignments|secrets|rules|controllers|apply>
serviceradar-cli notifications <ensure-k8s-alerts>
serviceradar-cli agent     <list>
serviceradar-cli edge      package <create|list|show|revoke|download>
serviceradar-cli edge      site <create|list|show|bundle>
serviceradar-cli edge      hub status
serviceradar-cli edge      install <agent|leaf|collector>
serviceradar-cli collector <create|list|show|revoke|download>
serviceradar-cli nats      account status
```

Help for any group:

```bash
serviceradar-cli help
serviceradar-cli auth help
serviceradar-cli dashboard --help     # delegates through to the dashboard subgroup
serviceradar-cli plugin --help
serviceradar-cli notifications help
serviceradar-cli edge help
serviceradar-cli collector help
```

## Bin names: `serviceradar-cli` and `srcloud`

The package installs the same CLI under two names: `serviceradar-cli` and
`srcloud`.

The `serviceradar-agent` RPM/deb ships `/usr/local/bin/serviceradar-cli` as a
deprecated alias of `srctl`, the Go helper on edge hosts. npm's default global
prefix on Linux is `/usr/local`, so on a host with the agent installed
`npm install -g @carverauto/serviceradar-cli` and the agent package fight over
`/usr/local/bin/serviceradar-cli`: whichever was installed last wins, and an
agent upgrade can silently replace this CLI with `srctl`. On edge hosts, use
`srcloud`. No ServiceRadar package ships a binary by that name.

For Kubernetes node alert setup, prerequisites, and the fire/clear probe,
see [Kubernetes node NotReady](../../docs/docs/notifications.md#kubernetes-node-notready).

## Single install for developers

`@carverauto/serviceradar-dashboard-sdk` declares `@carverauto/serviceradar-cli` in its
`dependencies`, so a customer building a dashboard runs only:

```bash
npm install @carverauto/serviceradar-dashboard-sdk
```

…and the CLI bin lands in `./node_modules/.bin/serviceradar-cli`. Project npm
scripts (`"dev": "serviceradar-cli dashboard dev"`) resolve it from the local
`.bin/`. For ad-hoc invocation: `npx serviceradar-cli ...`.

The legacy `serviceradar-dashboard` bin name is preserved as a transitional
alias that prints a deprecation notice and delegates to
`serviceradar-cli dashboard *`. Removal scheduled for the release after.

## Authoring loop

```bash
npm create @carverauto/dashboard my-dashboard
cd my-dashboard
npm run dev          # SDK harness with HMR
npm run validate     # static check
npm run build        # write dist/ for publish
serviceradar-cli auth login --instance https://serviceradar.example.com
serviceradar-cli dashboard publish --instance https://serviceradar.example.com --route my-dashboard
```

### Harness fixtures for actions and live events

A fixture file is either a frame array or an object. The object form can also
drive `api.actions` and `api.events` offline:

```json
{
  "frames": [{"id": "sites", "encoding": "json_rows", "results": []}],
  "actions": [{"id": "northbound:jam", "label": "Inject jam", "emits": [{"id": "evt-2", "log_provider": "plugin:demo"}]}],
  "events": [{"at_ms": 2000, "event": {"id": "evt-1", "log_provider": "plugin:demo", "severity_id": 4}}]
}
```

`events` replay on a timeline from the moment the fixture loads. A successful
invocation walks `dispatching`, `running`, `succeeded` and then delivers the
action's `emits` events. Subscriptions filter on the same keys as the production
host: `log_provider`, `log_name`, `class_uid`, `device_uid`, `min_severity_id`
and `metadata`.

### Resolving SRQL updates to fixtures

By default `srql.update` in the harness only logs the query. To make filter chips
and search work offline, name a resolver module in `dashboard.config.mjs`:

```js
export default {
  fixtures: {steady: "fixtures/steady.json", jam: "fixtures/jam.json"},
  fixtureResolver: "fixtures/resolve.js",
}
```

```js
// fixtures/resolve.js
export function resolveFixture({query, frameQueries, frames, fixtures, activeFixture}) {
  if (query.includes("status:fault")) return "jam"          // switch fixture
  return frames.map((frame) => ({...frame, results: frame.results?.slice(0, 5)}))  // or new frames
}
```

Return a fixture name to switch to, an array of frames (or `{frames}`) to show
instead, or nothing to leave the frames unchanged. The module is imported through
Vite, so it can import project code.

### Harness camera mock

The default `dashboard dev` harness uses canvas test patterns so you can
develop camera dashboards offline. The wall and catalog methods below
preview the planned host API. Their availability in the harness does not
imply support in the deployed host.

Configure the synthetic airport cameras in `dashboard.config.mjs`. See the
[config schema](schemas/dashboard-config.schema.json) for limits and defaults.

```js
export default {
  harness: {camera: {cameras: 120}},
}
```

Call `await api.camera.resolveSet({query: "in:cameras group:B", page: {limit: 32}})`
to list cameras in Terminal B. Use exactly one selector per request.

- `query` accepts `in:cameras` alone or with one of `group:A`, `group:B` or
  `group:C`. Other filters fail with `invalid_request`.
- `wall_id` accepts `all-cameras` (panel `main`) or `concourses` (panels `a`,
  `b`, `c`). Omit `panel_id` to select the first panel.

Supply a positive integer `page.limit`. The mock returns at most 100 cameras
per page. Pass `pagination.next_cursor` as `page.cursor` until it is null.

Every 17th camera is retired and omitted from results. Live opens and
snapshots of retired cameras such as `harness-cam-017` fail with
`camera_retired`, but recordings still play. Every 11th camera that is
not also retired appears as `missing`. Its live open fails without a reason
code. Camera IDs outside the estate still open and play.

There is no limit on how many cameras play at once.

Each view renders into an element and returns a handle with `onState` and
`close`. Declare the corresponding capability in the dashboard manifest.

- `wall(element, wallId)` requires `camera.stream.view`. It pages through
  the first panel nine tiles at a time.
- `playback(element, cameraId, {start, end})` requires `camera.recordings.view`.
  Use ISO-8601 timestamps with an explicit time zone and an end after the start.
- `snapshot(element, cameraId)` requires `camera.snapshot.view`. Its `ready`
  event reports `captured_at`, the last picture time for a missing camera.

### Mobile view

`mobile` in `dashboard.config.mjs` describes what the phone apps draw for the
package. It is data, not code: the view object itself, or the path of a `.json`
file (an exported dashboard works) or of a `.mjs` module with a default export.

```js
export default {
  manifest: {/* ... with a data frame "sites" that declares its limit */},
  mobile: "src/mobile-view.mjs",
}
```

```js
// src/mobile-view.mjs
export default {
  version: 1,
  panels: [
    {title: "Access points", visual_type: "stat", frame: "sites", data_binding: {value_field: "ap_count"}},
    {title: "Sites", visual_type: "map", layers: [{
      id: "sites", type: "scatterplot", frame: "sites", position: ["longitude", "latitude"],
      fill_color_field: "status", fill_color_map: {up: "ok", down: "critical"},
    }]},
  ],
}
```

`dashboard validate` and `dashboard build` check it against
`schemas/mobile-view.schema.json` and check that the frames, fields and variables
it names exist. `dashboard build` writes it to the manifest as `mobile_view`.
Servers that do not know that key refuse the package; build for them with
`--no-mobile-view`.

`dashboard dev` shows the view at `/mobile` at phone size, in light and dark, drawn
from the sample frames, and redraws it when the file changes. A view written
directly in `dashboard.config.mjs` needs a restart. The page has no background map,
and panels with their own `srql_query` have no sample rows.

### Offline use

`npm run dev` loads Mapbox GL and deck.gl from the project's `node_modules`, so
after `npm install` the harness needs no network for its libraries. Mapbox basemap
tiles still need network; plan-view dashboards built on the SDK's orthographic
canvas need none. The legacy `?advanced` harness loads its libraries from esm.sh.

## Auth

`serviceradar-cli auth login --instance <url>` runs the OAuth 2.0 Device
Authorization Grant flow (RFC 8628) against `/api/v1/cli/auth/device` and
`/api/v1/cli/auth/token`. A 404 on those endpoints falls back to manual
token paste. TLS failures (private/corporate CAs) are not treated as a
missing endpoint: Node does not use the OS trust store, so put the
issuer PEM at `~/.config/serviceradar/ca-bundle.pem` or pass `--ca-file`
/ `SERVICERADAR_CA_FILE` / `NODE_EXTRA_CA_CERTS`. Tokens persist to
`~/.config/serviceradar/credentials.json` (mode 0600), keyed by instance URL.

Without `--scope`, login requests `dashboard.publish edge.manage`, which
covers dashboard publishing and the edge onboarding commands below. Pass
`--scope` (space- or comma-separated) to request something else, such as
`--scope "plugin.publish plugins.manage"`. If the instance's CLI auth policy
does not allow `edge.manage` yet, login fails with `invalid_scope` and says
so. It does not fall back to a narrower token.

`--web` (PKCE with a localhost callback) needs `/api/v1/cli/auth/authorize`
and `/api/v1/cli/auth/token`. A 404 from either fails `--web` with
"not supported by this server"; use the default device flow there.

`auth status` prints the resolved identity and granted scopes without leaking the token.
`auth logout` removes a credential entry.

## Import devices and cameras

Generate a template locally with `serviceradar-cli devices template --format csv`
or use the default JSON format. Replace the sample rows before importing.
Each row needs an `ip` or `hostname`. JSON uses an object with a `devices`
array and accepts tags as a list of strings. In CSV, separate tags with
`|`, for example `vendor=axis|site=site-alpha`. The importer keeps extra CSV
columns as metadata, including the inventory fields `name`, `mac`,
`vendor_name`, `model` and `zone`. The optional `device_groups` column is
reserved for membership assignments and is excluded from CSV metadata.
In JSON, use the same [group path format](../../docs/docs/rbac-and-roles.md#managing-device-groups-and-grants)
as a single string in `device_groups`.

Both preview and import require a user-bound API token with `write` or
`admin` scope and the user's `devices.import` permission. CLI login scopes
alone cannot access this endpoint. Set `SERVICERADAR_TOKEN` or pass `--token`.

```bash
serviceradar-cli devices template > cameras.json
# Edit cameras.json, then check the rows before writing.
serviceradar-cli devices import --instance https://monitor.example.com --file cameras.json --dry-run --json
```

Use a `.json` or `.csv` file. Add `--partition <slug>` to supply a default
for rows without a partition. A row's own partition takes precedence.
Dry runs validate the input without DNS resolution, writes or credential
rule reconciliation. Review `invalid`, `errors` and `group_errors`, then repeat
the command without `--dry-run` to create or update inventory.

The CLI batches requests to `POST /api/admin/devices/import` automatically
(up to 500 devices per request, including at most 100 hostname-only rows).
Valid rows can commit even when others fail. Check `failed`, `errors` and
`group_errors` in the `--json` summary even after a successful exit. A group
assignment error does not increase the device failure count. The final write batch
requests one reconciliation for the whole import. `reconcile_enqueued`
reports whether the job was queued.

With `settings.credentials.manage`, the API can also return
`matching_credential_rules` for valid dry-run rows or successfully written
rows. The CLI sums each rule's `matched_count` by rule ID across batches.
An empty list means the preview found no matches. An omitted field means
no preview was returned.

For unmatched devices, the CLI prints `suggested_target_query` when the API
supplies a single distinct suggestion across batches. Review that SRQL query
in `/settings/networks/credentials/new` before saving a rule.

## Edge onboarding

The `agent`, `edge`, `collector` and `nats` groups do the whole edge
onboarding from a terminal against a hosted tenant. Every API command takes
`--instance <url>` (or `SERVICERADAR_INSTANCE`), accepts `--json` for one JSON
document on stdout (an array for lists), and prints a table otherwise. A
401 tells you to run `auth login` again. A 403 `insufficient_scope` tells you
the token lacks `edge.manage` and to run `auth login` again. Any other 403
names the `settings.edge.manage` permission your account needs.

The `edge install` helpers run on the edge host as root. Each prints every
action before taking it, and `--dry-run` prints the plan without root and
without changing anything. `edge install agent` downloads the package for
`--version` from
`https://github.com/carverauto/serviceradar/releases/download/v<ver>/`, and
`--version` is required because the agent must match the tenant. `edge install
leaf` and `edge install collector` omit `--version` to download the matching
package from the latest GitHub release; pass `--version` to pin one.
`--format rpm|deb` and `--arch` override host detection. `edge install leaf`
and `edge install collector` require an enrolled, running host agent whose
packaged enrollment published host-trust. A host enrolled before that record
existed needs re-enrollment first
([Managed component certificates](../../docs/managed-component-certificates.md)).
They register one managed component for that host service, pin the deployment
policy public key, wait until the agent has installed certificates and
activated the service, and confirm the managed systemd unit stays active across
three checks. Activation is separate from receiver enforcement.
`edge hub status` reports hub certificate-authorization readiness and chart
identity coverage from the bootstrap endpoint, warning on uncovered identities.
`edge install leaf` checks hub readiness before downloading packages or changing
the host (treating chart identity coverage as advisory); `edge install
collector` keeps local onboarding when the hub is disconnected. Certificate
lifecycle and NATS/hub readiness details are in
[Managed component certificates](../../docs/managed-component-certificates.md).
A site-assigned collector requires that site's managed leaf, then stores the
local leaf binding. Neither command runs a leaf or collector bundle script.

### Walkthrough: Oracle Linux 9 edge host

On the edge host (Node 20+), work in a root shell. The install helpers need
root, they read root's `~/.config/serviceradar` credentials, and RHEL-family
`sudo` drops `/usr/local/bin` from `PATH` (`secure_path`).

```bash
sudo -i
dnf module install -y nodejs:20           # or any Node >= 20
npm install -g @carverauto/serviceradar-cli
export SERVICERADAR_INSTANCE=https://tenant.example
export SR_VERSION=1.4.81                  # the release the tenant runs; the agent package must match

# 1. Log in. The default scopes include edge.manage.
srcloud auth login --no-browser
srcloud nats account status

# 2. Create an edge site. This records the site. The host installs its leaf
#    after the agent is enrolled.
srcloud edge site create --name "Branch office 1"
#    → prints the site id; `srcloud edge site show <site-id>` reports the leaf status

# 3. Create an agent package. This prints the package id, a one-time
#    edgepkg-v3 onboarding token, and (when returned by the instance) the
#    deployment's onboarding token public key.
srcloud edge package create --label branch-office-1 --component-type agent

# 4. Install and enroll the agent: downloads serviceradar-agent, runs
#    `dnf install`, runs `srctl enroll --core-url $SERVICERADAR_INSTANCE --token ...`
#    with SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY set, then enables and
#    restarts serviceradar-agent.service. Pass --token-public-key or export
#    SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY.
srcloud edge install agent --package <package-id> --token '<onboarding-token>' --token-public-key '<token-public-key>' --version $SR_VERSION
srcloud agent list

# 5. Check hub readiness (`srcloud edge hub status`), then install the local
#    NATS leaf after the site's leaf server has an upstream URL. This command
#    does not poll. A leaf_not_ready response means retry once `edge site show`
#    reports that server. It requires the enrolled agent and a ready hub,
#    downloads the latest serviceradar-nats release unless --version is set,
#    registers the managed leaf, and waits for certificate installation and
#    service activation. Pass --advertise-url tls://<reachable-host>:4222 when
#    the collector-facing address is not the unambiguous host address.
srcloud edge hub status
srcloud edge install leaf --site <site-id>

# 6. Add collectors on that enrolled host. Install the managed leaf first
#    when the collector uses --edge-site. Each install downloads the latest
#    matching package and uses the operator login, not the collector
#    enrollment token. flowgger and otel are logs; netflow and sflow are
#    flow; trapd is SNMP traps; bmp is BMP.
srcloud collector create --type flowgger --edge-site <site-id>
srcloud edge install collector --id <collector-id>
srcloud collector create --type netflow --edge-site <site-id>
srcloud edge install collector --id <collector-id>
```

Packages and sites can be created from a workstation too. Only the
`edge install` steps have to run on the edge host.

Notes:

- `edge package download <id> --token <t>` fetches the agent bundle tarball,
  and that marks the package delivered. The same token then cannot be used by
  `edge install agent`, so use one or the other.
- `edge site bundle <id> --wait [-o file]` downloads the leaf bundle by itself,
  polling while the server answers `409 leaf_not_ready`. Tune it with
  `--interval`/`--timeout` (seconds).
- `collector download <id> --token <t> [-o file]` fetches a collector bundle
  without logging in. `-o -` writes it to stdout.
- Collector types map to release packages as follows: `flowgger` and `otel`
  use `serviceradar-log-collector`, `netflow` and `sflow` use
  `serviceradar-flow-collector`, `trapd` uses `serviceradar-trapd`, and `bmp`
  uses `serviceradar-bmp-collector`.
- `install leaf` and `install collector` call the API with the operator
  bearer. Their `--token` flag is not that bearer and is not the collector
  enrollment token. Pass the bearer with `--api-token`, or rely on the stored
  credential or `SERVICERADAR_TOKEN`. The instance URL must be HTTPS, except
  for a loopback development instance. `--server-hosts` lists extra DNS names
  or IP addresses for the component server certificate.

## Publish

`serviceradar-cli dashboard publish --instance <url> [--route <slug>] [--enable] [--yes]`
posts the built manifest + renderer to `/api/v1/dashboard-packages` as a
multipart upload. The bearer JWT must carry the `dashboard.publish` scope
(minted by `auth login`) and the user must hold the `cli.dashboard.publish`
RBAC permission.

Behavior worth knowing about:

- **Idempotent re-publish.** Pushing the same `manifest.id@version` whose
  renderer SHA256 matches the persisted `content_hash` and whose normalized
  manifest (excluding `source`) matches the stored manifest is safe to retry
  and returns `result: "idempotent_noop"`. A complete prior publish is
  unchanged. If the prior attempt persisted the package row but failed to store
  its renderer, the retry stores the missing object and records its key before
  returning success.
- **Version conflict.** If the server returns 409 `version_already_published`,
  bump `manifest.version` before retrying. See
  [Updating dashboard packages](../../docs/docs/dashboard-sdk.md#updating-dashboard-packages).
- **Slug ownership.** A `--route <slug>` belongs to one `dashboard_id` while
  enabled. Trying to bind a slug that's already enabled for a different
  dashboard returns 409 `slug_in_use` with the conflicting `owner_dashboard_id`.
  Pick a different `--route` or have an admin disable the existing dashboard
  first.
- **Slug regex.** Slugs must match `^[a-z0-9][a-z0-9-]{1,62}$`; anything
  else returns 400 `invalid_route`.
- **Per-token rate limit.** 10 publishes/minute/JWT (429 + `Retry-After`),
  30/min for enable/disable.
- **Disable is symmetric.** `serviceradar-cli` does not ship `dashboard
  disable` directly today; use the API at
  `POST /api/v1/dashboard-packages/:id/disable` or the Settings UI.

The CLI surfaces structured server errors with actionable hints for each
of these cases — the raw HTTP status and `error` code are also included so
they can be parsed by automation.

## List / Status

`serviceradar-cli dashboard list --instance <url> [--token <bearer>]`
fetches all dashboard packages installed on an instance and prints one row
per package: manifest id, version, enabled state, and route(s). Requires the
`dashboards.packages.view_all` permission (not the `dashboard.publish` scope —
minting a publish token does not grant this).

`serviceradar-cli dashboard status --instance <url> [--config dashboard.config.mjs] [--token <bearer>]`
reads the local project's `manifest.id` and `manifest.version` from
`dashboard.config.mjs`, then queries `GET /api/v1/dashboard-packages/:id`.
A 404 means the package is not yet installed and is reported as information,
not an error. When the versions match it prints `up to date`; when they differ
it suggests the publish command.

`serviceradar-cli doctor --instance <url>` now also fetches and prints the
installed version alongside the locally declared version when `--instance` is
given and a `manifest.id` is present in the config.

## Wasm plugins

`serviceradar-cli plugin` publishes Wasm check plugins to an instance, so a
developer can push a build from a workstation or CI instead of uploading through
the admin UI.

```bash
serviceradar-cli plugin init my-probe --template go   # or --template rust
cd my-probe
tinygo build -target=wasi -no-debug -o plugin.wasm ./
serviceradar-cli plugin validate
serviceradar-cli auth login --instance https://serviceradar.example.com --scope plugin.publish
serviceradar-cli plugin publish --instance https://serviceradar.example.com
serviceradar-cli plugin status --instance https://serviceradar.example.com --id <package-id>
```

From a Bazel workspace, pass `--bundle` to publish directly from the zip artifact
without needing the source directory checked out:

```bash
serviceradar-cli plugin publish --instance https://serviceradar.example.com \
  --bundle bazel-bin/build/wasm_plugins/my-probe_bundle.zip
```

`init` scaffolds against the language SDKs — the Go template builds with TinyGo
against `serviceradar-sdk-go`, the Rust template targets `wasm32-wasip1` against
`serviceradar-sdk-rust`. Neither SDK needs a CLI of its own: publishing acts on
the built `plugin.wasm` plus `plugin.yaml`, so it is not language-specific.

`publish` stages the package and uploads its bundle. It does **not** activate the
plugin — an administrator approves it in Settings -> Agents -> Plugins, where the
capabilities the manifest requests are reviewed and can be approved more
narrowly than requested. `status` reports that outcome.

The token needs the `plugin.publish` scope, which is separate from
`dashboard.publish`: a token minted for one cannot reach the other's endpoints.
Request both with `--scope "dashboard.publish plugin.publish"`. The scope only
makes the operation requestable; the account still needs the `plugins.stage`
permission.

## Plugin configuration playbooks

Use the authenticated admin API to manage credential-backed plugin configuration.
See [Credential Management](../../docs/docs/credentials.md#managing-credentials-from-the-api)
for the API contract, permissions, and upgrade prerequisites.

`serviceradar-cli plugin` wraps those surfaces one by one
(`assignments|secrets|rules|controllers <list|get|create|update|enable|disable|rotate>
--instance <url> --body '<json>'`), and `plugin apply` applies a whole
playbook idempotently. Start from the
[example playbook](../../playbooks/demo-plugins.yaml):

```bash
serviceradar-cli auth login --instance https://serviceradar.example.com --scope plugins.manage
serviceradar-cli plugin apply --instance https://serviceradar.example.com --file playbooks/demo-plugins.yaml
```

The playbook holds non-secret params only. Secret values are read from the
environment variables named in each entry's `values_from` map when creating a
missing secret; matching secrets are kept without reading or rotating their
values. Secret reference names must be unique within the playbook, even across
providers. Rules and controllers refer to these names, not literal secret IDs.

Add `--dry-run` to preview operations without writes. It checks environment
values needed for new secrets and approved packages needed for manual
assignments, but does not submit payloads for server-side validation. Apply
writes sequentially; an error can leave earlier operations applied. Correct
the error and rerun to converge the remaining configuration.

## Repository structure

```text
js/cli/
├── bin/
│   ├── serviceradar-cli.js          # 5-line shim → ../dist/cli.js
│   └── serviceradar-dashboard.js    # transitional alias → serviceradar-cli
├── src/                             # CLI implementation (TypeScript)
│   ├── cli.ts, args.ts, config.ts, manifest.ts, validation.ts,
│   │   doctor.ts, paths.ts, utils.ts
│   ├── auth/                        # auth/{credentials,login,status,logout,index}.ts
│   ├── dashboard/                   # dashboard/{init,build,manifest,validate,
│                                    #            dev,publish,import,list,status,
│                                    #            resolve,css,css-plugin,mobile-view,
│                                    #            dev-mobile,index}.ts
│   ├── devices/                     # device import and templates
│   ├── edge/                        # agent, edge package/site/hub/install, collector, nats
│   ├── notifications/               # notifications/ensure_k8s_alerts.ts
│   └── plugin/                      # plugin init, validate, publish, apply
├── dist/                            # generated by `npm run build` (compiled JS + sourcemaps)
├── harness/                         # browser-side dev harness
│   ├── index.html                   # legacy form-field harness (preserved at /?advanced)
│   ├── harness.js
│   ├── dev.js                       # HMR runtime
│   ├── camera.js                    # offline camera API mock
│   ├── camera-estate.js             # synthetic cameras, walls, set paging
│   ├── camera-views.js              # wall, playback and poster mocks
│   ├── camera-draw.js               # canvas test pattern
│   ├── runtime.js                   # offline action / event / refresh mocks
│   ├── mobile*.js, mobile.css       # /mobile: the mobile view at phone size
│   └── dev.css
├── schemas/
│   ├── dashboard-config.schema.json # ajv-validated dashboard config schema
│   └── mobile-view.schema.json      # the `mobile` view inside it
├── templates/                       # scaffolder templates
│   ├── react-map/
│   ├── react-table/
│   ├── react-blank/
│   └── blueprint/
├── tests/
├── tsconfig.json                    # tsc --noEmit (`npm run typecheck`)
├── tsconfig.build.json              # tsc emit to dist/ (`npm run build`)
└── package.json
```

## Build flow

The CLI source ships in `src/` as TypeScript; the published tarball
ships compiled JS + sourcemaps in `dist/`. The bins under `bin/` are
5-line shims that import from `dist/`. The split is deliberate:

- Source is the only thing kept in git, so diffs and reviews stay
  readable.
- The published tarball is what consumers actually run; shipping
  compiled JS + sourcemaps from `dist/` keeps the install path
  toolchain-free.
- `prepublishOnly` runs `npm run build` as a local guard, but the
  canonical release path is the CI workflow — see **Release** below.

`npm run typecheck` runs `tsc --noEmit` against `src/**/*.ts`.
`npm run build` compiles `src/` to `dist/` via `tsconfig.build.json`
(`outDir: dist`, `sourceMap: true`). `npm test` rebuilds first so
tests always exercise the shipped code path. It also runs
`npm run build:managed-host`, which bundles `src/edge/managed.ts` into the
gitignored `managed-host.mjs` that `tests/managed-host.test.mjs` imports;
the Bazel target `//js/cli:managed_host_bundle` builds the same module.
`npm run ci` runs
typecheck → build → test → pack dry-run, mirroring CI.

## Development

The CLI is a leaf package — no `@carverauto/*` runtime deps. To work on
it, `cd js/cli && npm install` then `npm run ci` (typecheck → build →
test → pack dry-run). The bazel target `//js/cli:ci` runs the same
pipeline opt-in.

## Release

1. Bump `version` in `package.json` (and `package-lock.json`); update `CHANGELOG.md`.
2. Push a tag `cli-v<version>` (e.g. `cli-v0.1.7`).

The `.github/workflows/cli-npm-publish.yml` workflow triggers on that tag, builds
from a clean checkout, verifies that every `src/*.ts` has compiled output in the
packed tarball, and publishes to npm with provenance via OIDC trusted publishing.
Do not run `npm publish` by hand — the 0.1.6 incident shows that a manual publish
from a working directory with a stale `dist/` silently ships the wrong build.

## Documentation

The canonical Dashboard SDK + CLI reference lives on the developer portal:
[`developer.serviceradar.cloud/docs/v2/dashboard-sdk`](https://developer.serviceradar.cloud/docs/v2/dashboard-sdk).

## Review and run Ansible maintenance

Use a user-bound ServiceRadar API token through the protected CLI credential
store or `SERVICERADAR_TOKEN`. Use a write-capable token for queries, prepare,
launch and scheduling. Default device-code grants do not authorize these
routes. ServiceRadar checks the active user and RBAC on each request. The
CLI never connects to AWX. The Go helper forwards `srctl ansible` to the
companion `serviceradar-cli` installed on PATH.

Choose the reviewed, input-free package maintenance playbook UUID in the
Ansible catalog. The playbook determines what runs. Start with a canary.

```sh
serviceradar-cli ansible upgrade "$PLAYBOOK" --instance "$URL" --devices "$CANARY" --mode check
serviceradar-cli ansible upgrade "$PLAYBOOK" --instance "$URL" --devices "$CANARY" --mode check --confirm "$DIGEST"
serviceradar-cli ansible show "$OPERATION" --instance "$URL"
serviceradar-cli ansible prepare "$PLAYBOOK" --instance "$URL" --srql 'in:agents'
serviceradar-cli ansible launch "$PLAYBOOK" --instance "$URL" --srql 'in:agents' --confirm "$DIGEST"
serviceradar-cli ansible upgrade "$PLAYBOOK" --instance "$URL" --group "$GROUP"
serviceradar-cli ansible list --instance "$URL"
```

Inspect each preview and use its own confirmation digest. Changing from check
to run requires another preview. A digest confirms a selection, not authority.
The server resolves current bindings again. Verify operation history before
retrying an interrupted launch. Read requires `ansible.runs.view`, launch
requires both `ansible.runs.launch` and `ansible.runs.view`, and group and agent targeting also require
`devices.view`. Each selection must fit one approved controller inventory
and contain 1–500 devices. Agent rows need a reciprocal device link.
Both `--srql` and `-srql` page all results and reject explicit `limit:` clauses.
The CLI refuses partial mappings and requires a fresh preview after AWX host
identity or address changes. Package upgrades require an explicit `ansible_host`. Use separate groups per site and separate
operations for quorum peers.

Create groups at `/settings/auth/device-groups` and add members from Devices
using bulk group assignment. A parent includes all descendants. Membership
does not confer launch rights.

```sh
serviceradar-cli ansible schedule "$PLAYBOOK" --instance "$URL" --group "$GROUP" --weekly Sun@03:00
serviceradar-cli ansible schedule "$PLAYBOOK" --instance "$URL" --group "$GROUP" --weekly Sun@03:00 --confirm "$DIGEST"
serviceradar-cli ansible schedules --instance "$URL"
serviceradar-cli ansible revoke "$SCHEDULE" --instance "$URL" --yes
```

Weekly times are UTC. Scheduling also requires `ansible.schedules.manage`.
Listing your schedules requires `ansible.schedules.view`. The owner delegates
only a run with no variables or callback actions. Approval lasts at most 90 days
and ends by binding expiry. Binding reviews default to one hour and normally
last at most 24 hours. For repeated weekly runs, explicitly request up to
2592000 seconds (30 days) for `upgrade-linux-packages.yml` with no inputs,
callbacks or user survey fields. Both preparation and approval require
`ansible.controllers.manage`, `ansible.schedules.manage` and `ansible.runs.launch`.
Only the two required dispatch markers may appear in the survey. The evaluator pauses on drift, denied authority,
missed windows over 15 minutes or lack of prior success. Review a new schedule
after resolving the cause. Check operation history for a stuck claim before
revoking and replacing it. Revocation stops future runs and cannot undo a
dispatched operation.

# `@carverauto/serviceradar-cli` Changelog

## 0.4.0

- Preview camera sets, walls, playback and snapshots offline
  in `dashboard dev`. See the [camera mock guide](README.md#harness-camera-mock).
- `mobile` in `dashboard.config` describes what the phone apps draw for a package:
  the view itself, or the path of a `.json` file or `.mjs` module. `dashboard
  validate` and `dashboard build` check it, and `dashboard build` writes it to the
  manifest as `mobile_view`. `--no-mobile-view` leaves it out, for servers that do
  not know the key.
- `dashboard dev` shows the mobile view at `/mobile` at phone size, drawn from the
  sample frames, and redraws it when its file changes.
- The `react-map` template has a mobile view, and lists its frame's `fields` as names,
  the only form servers accept.
- `devices template` and `devices import` create or update devices and cameras in
  bulk from a `.json` or `.csv` file. `--dry-run` checks the rows without writing.
  See [Import devices and cameras](README.md#import-devices-and-cameras).
- Every dashboard template installs `@carverauto/serviceradar-dashboard-sdk@^0.5.0`,
  the first SDK that brings in this CLI. The older SDKs install a CLI that refuses
  the `mobile` setting of the `react-map` template.

## 0.3.0

- Solution Pack authoring and signing CLI: `serviceradar-cli pack <validate|build|keygen|sign|verify|index>`
  for validating pack manifests, building deterministic `.srpack` archives,
  generating Ed25519 keypairs, signing/verifying pack bundles, and generating
  signed catalog `index.json` manifests.
- `pack validate` rejects a `stateful_alert_rule` whose `match` or
  `match.recovery` uses a key the alert engine does not read
  (`unknown_match_key`).
- Added the `serviceradar` bin alias alongside `serviceradar-cli` and `srcloud`.
- `edge package create` prints the deployment's `onboarding_token_public_key`
  in the suggested install command (and includes it in `--json`) when returned
  by the instance, or points to `Settings -> Edge onboarding` when an older
  instance omits it.
- `edge install agent` requires `--token-public-key` (or
  `SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY`) in base64 or base64url and passes
  it to `srctl enroll` in the child environment.
- `edge install leaf` and `edge install collector` require an enrolled host
  agent. They register a managed component and wait for agent certificate
  installation and service activation, then confirm the managed unit stays
  active across three checks. They no longer apply a leaf `setup.sh`
  or collector `update.sh` bundle, and they do not wait for `serviceradar-nats`
  before configuring a site-assigned collector.
- `dashboard build` inlines imported `.css` into the single `renderer.js`.
  Styles are scoped to the mount root and removed on `destroy()`. The build
  fails on an external `@import`, an external font, any other external `url()`,
  a non-inlineable font asset, or a sidecar asset. `dashboard dev` applies the
  same stylesheet handling with Vite dev-server URLs allowed.
- `dashboard build` and `dashboard dev` resolve optional `@blueprintjs/core`,
  `@blueprintjs/icons` and `@blueprintjs/select` from the project. Aliases in
  `dashboard.config.mjs` still take precedence. `doctor` prints their installed
  versions when any of them is present.
- `dashboard init --template blueprint` scaffolds a Blueprint v6 dashboard on
  `@carverauto/serviceradar-dashboard-sdk/blueprint`.

## 0.2.2

- Require `vite` `^7.3.7`, the first 7.x release with the fixes for the dev
  server's `server.fs` checks, cross-origin requests through custom middleware,
  and the bundled `launch-editor`. `dashboard dev` runs Vite in middleware mode,
  so the older floor let an install keep an affected version.

## 0.2.1

- `edge install leaf` and `edge install collector` download the matching package
  from the latest GitHub release when `--version` is omitted. `--version` still
  pins a release. `edge install agent` still requires `--version`.
- Leaf install confirms `serviceradar-nats` is active after `setup.sh`. A
  collector bound to an edge site is not configured until that service is
  active, and its bundle writes to the local leaf.

## 0.2.0

- Edge onboarding from the CLI: `agent list`; `edge package create|list|show|revoke|download`;
  `edge site create|list|show|bundle [--wait]`; `collector create|list|show|revoke|download`;
  `nats account status`. All support `--json`, print tables otherwise, and turn 401/403
  (including a token missing the `edge.manage` scope) into a "re-run `auth login`" hint.
- `edge install agent|leaf|collector`: root-only edge-host helpers that install the matching
  release RPM/deb for `--version`, then enroll the agent (`srctl enroll`) or apply the leaf or
  collector bundle. Every action is printed first; `--dry-run` prints the plan only.
- `auth login` requests `dashboard.publish edge.manage` by default. `--scope` still overrides
  and now accepts commas. A server policy that refuses the scope is reported, not papered over.
- `auth login --web` fails with "not supported by this server" when the PKCE authorize
  or token endpoint is not routed, instead of falling back to manual token paste.
- New `srcloud` bin alias. The agent package's `/usr/local/bin/serviceradar-cli` (an `srctl`
  alias) collides with this package's bin when npm's global prefix is `/usr/local`.
- `-o <file>` short flag for download commands.

## 0.1.10

- Add `fixtureResolver` for `dashboard dev`: a project-relative module with a
  named `resolveFixture` export can map `srql.update` calls to another fixture,
  replacement frames, or no change so filter chips and search work offline.
- Extend the HMR harness host library injection with the deck.gl core exports
  used by plan-view dashboards (`Deck` and `OrthographicView`) while continuing
  to serve harness libraries from the local npm dependency graph.
- `react-map` template: the site scatter goes through `useScreenLod` from
  `@carverauto/serviceradar-dashboard-sdk@^0.3.0`. Zoomed out, the map draws one
  marker per screen cell, sized by how many sites it holds; from zoom 5 it
  draws each site. Clicking a group flies to it. A new `dense-synthetic` fixture
  of about 1,400 invented sites makes the switch visible in `dashboard dev`.
  The `sites` frame limit rises from 500 to 2000.

## 0.1.9

- `dashboard list --instance <url>`: new subcommand. Lists all dashboard packages
  installed on an instance — manifest id, version, enabled state, and route slug.
  Requires `dashboards.packages.view_all` on the instance; does NOT require a
  publish-scoped token.
- `dashboard status --instance <url>`: new subcommand. Reads the current project's
  `dashboard.config.mjs` for its manifest id and declared version, queries the
  instance for that package, and reports whether the versions match. A not-installed
  result is reported as information, not an error.
- `doctor --instance <url>`: when `--instance` is provided and the project has a
  declared manifest id, `doctor` now shows the version installed on that instance
  alongside the local declared version.

## 0.1.8

- `dashboard publish` reports the manifest id the author wrote. The instance
  keys packages by a UUID and returns it as `payload.id`; the CLI preferred
  that over `manifest.id`, so a successful publish printed the server UUID as
  the package identity. That value is not in the author's project and does not
  match the output the publishing docs describe. It now prints
  `✓ Published com.example.board@0.1.0 (00000000-0000-4000-8000-000000000001)`,
  keeping the server id visible for support and hand API calls while leading
  with the manifest id. The Enabled line and the idempotent re-publish line
  get the same treatment. The UUID is still what the enable endpoint's path
  uses. Only the display changed.

## 0.1.7

Re-release of the changes below. **0.1.6 shipped without them**: it was
published from a tree whose `dist/` predated the fix, so the tarball contained
the previous build. npm versions are immutable, so the corrected build goes out
as 0.1.7. Anything depending on `^0.1.6` to get the resolution fix must move to
`^0.1.7`.

- Resolve the dashboard project's `react`, `react-dom`, and
  `@carverauto/serviceradar-dashboard-sdk` through Node's module resolution
  instead of a literal `<projectDir>/node_modules/<package>` path. A hand-joined
  path is only correct when the project sits at the root of its own install tree,
  so any dashboard whose dependencies were hoisted — every npm-workspaces
  monorepo — had the CLI looking in the one directory the package is not.
  `dashboard dev` failed in esbuild with `Cannot read file: …/node_modules/react`,
  `dashboard build` failed in vite with `Could not load …`, and `doctor` reported
  an installed SDK as "not resolvable from this project". Project-local installs
  resolve exactly as before and produce byte-identical renderer output.
- Let a `vite.resolve.alias` entry from `dashboard.config.mjs` override the CLI's
  own alias in `dashboard dev`, as it already did in `dashboard build`. `dev`
  built its alias **array** with the CLI's entries first and the config's appended
  last; because alias matching is first-match-wins, the CLI's `react` entry always
  shadowed the author's. Overriding React in `dev` was silently impossible while
  the identical config worked in `build`. Author entries now come first in both.
- Fail with an actionable message when a dashboard dependency genuinely cannot be
  resolved — naming the package and suggesting `npm install` — instead of letting
  esbuild or vite report a bare filesystem path from inside `node_modules`.
- Consumers carrying a workaround that symlinks `react` / `react-dom` / the SDK
  into each dashboard to satisfy the old path can drop it once on this release.

## 0.1.5

- Report why a request failed instead of printing a bare `fetch failed`. Node
  surfaces every fetch fault as `TypeError: fetch failed` and hides the reason
  on `error.cause`, so the top-level handler printed nothing actionable. It now
  walks the cause chain — including into an `AggregateError`'s members, which a
  dual-stack host produces — and prints the reason and its code.
- Treat a TLS trust failure as a TLS trust failure. `auth login` previously
  wrapped *any* fetch throw as `DEVICE_CODE_UNAVAILABLE` and reported it as
  "Device-code login is not available on this instance yet", which sent people
  looking for a missing server endpoint when the handshake had never completed.
- Load extra CA material for instances behind a private/corporate issuer: a PEM
  at `~/.config/serviceradar/ca-bundle.pem`, `--ca-file`, `SERVICERADAR_CA_FILE`,
  or `NODE_EXTRA_CA_CERTS`. Because Node reads `NODE_EXTRA_CA_CERTS` only at
  process start, the CLI re-execs once when it finds a bundle that is not yet
  loaded. `--ca-file=<path>` and `--ca-file <path>` are both accepted.
- `dashboard publish` no longer loses the reason an upload failed, and says
  explicitly when the package uploaded but the follow-up `--enable` call did
  not — retrying the whole publish in that state returns
  `version_already_published`.
- `doctor` names a PEM sitting in the config directory under a name the CLI will
  not load, rather than reporting "no extra CA file" while one is right there.

## 0.1.4

- Serve Mapbox GL JS and deck.gl HMR harness libraries from the CLI npm
  dependency graph instead of browser-side CDN imports. This avoids blank local
  dashboards when corporate networks block `esm.sh` or external module imports.
- Add a collapsible dev harness side panel so full-screen dashboard testing can
  reclaim the right-side tools space.
- Prefer explicit CLI/env/settings Mapbox tokens over saved local dev tokens,
  avoiding stale localStorage credentials during handoff testing.

## 0.1.3

- Fix `dashboard dev` HMR host library injection so browser-module dashboards
  receive `api.libraries.mapboxgl` and deck.gl constructors just like the
  legacy harness.
- Let `dashboard dev` read Mapbox tokens from `SERVICERADAR_MAPBOX_TOKEN` and
  `MAPBOX_ACCESS_TOKEN` in addition to `MAPBOX_TOKEN` and `--mapbox-token`.

## 0.1.2

- Fix `dashboard dev` HMR harness startup by registering the harness JS/CSS
  modules with Vite before import analysis runs. This restores `npm run dev`
  for dashboard packages that use the default HMR mode.

## 0.1.0 (initial)

The canonical ServiceRadar developer CLI, split out from
`@carverauto/serviceradar-dashboard-sdk`. Lives in the ServiceRadar monorepo at
`~/src/serviceradar/js/cli/` and ships independently to npm.

### Subcommand groups

- `serviceradar-cli auth <login|status|logout>` — RFC 8628 device-code flow
  against the configured ServiceRadar instance. Falls back to a manual-token
  paste when the instance does not yet expose `/api/v1/cli/auth/device` and
  `/api/v1/cli/auth/token`. Persists tokens to
  `~/.config/serviceradar/credentials.json` (mode 0600), keyed by instance URL.
- `serviceradar-cli dashboard <init|build|dev|validate|manifest|publish|import>`
  — full dashboard authoring loop, formerly under the standalone
  `serviceradar-dashboard` bin.
- `serviceradar-cli doctor` — print Node, npm, Vite, SDK versions plus
  project config path, renderer entry, and credential summary.
- `serviceradar-cli --version` — print installed CLI version.

### Renames

- The `serviceradar-dashboard` bin name is preserved as a transitional alias
  that prints a deprecation notice and routes to `serviceradar-cli dashboard *`.
  Removal scheduled for the release after the next minor version.

### Single install for developers

`@carverauto/serviceradar-dashboard-sdk` declares `@carverauto/serviceradar-cli` in its
`dependencies`, so `npm install @carverauto/serviceradar-dashboard-sdk` lands the CLI in
`./node_modules/.bin/serviceradar-cli` automatically. Project npm scripts
(`"dev": "serviceradar-cli dashboard dev"`) resolve through the local `.bin/`.
For ad-hoc invocation: `npx serviceradar-cli ...`.

### Dev loop

The `dashboard dev` subcommand runs Vite in middleware mode and serves the
SDK browser harness against the project's renderer entry. Edits to source
files trigger HMR; the renderer remounts in place against the same root with
a fresh host API. Pass `--no-hmr` for the legacy build-once-and-serve
behavior; this flag is removed one minor version after the new default lands.
The legacy form-field harness is preserved at `/?advanced` for tests against
manually-built `dist/` artifacts.

### Auth coordination

`auth login` device-code flow targets `/api/v1/cli/auth/device` and
`/api/v1/cli/auth/token` on the ServiceRadar instance. **These endpoints are
new ServiceRadar API work** and have not yet shipped at the time of this
release. Until they do, the CLI falls back to manual token paste — paste a
long-lived token from the ServiceRadar UI when prompted.

### Publish

`dashboard publish --instance <url> [--route <slug>] [--enable] [--yes]`
verifies the manifest digest matches the renderer artifact, resolves a bearer
token from `--token` flag → `SERVICERADAR_TOKEN` env → stored credential, and
POSTs the manifest + renderer to `${instance}/api/v1/dashboard-packages`.
With `--enable`, follows up with `POST /api/v1/dashboard-packages/<id>/enable`
so the dashboard is live without an admin step.

### Templates

`serviceradar-cli dashboard init <name> --template <react-blank|react-table|react-map>`
scaffolds a project from one of three included templates. Each template
swizzles `__PACKAGE_ID__`, `__PACKAGE_NAME__`, and `__DASHBOARD_TITLE__` into
project-specific values, runs `npm install`, and prints next-step instructions.

### Out of scope for 0.1

- `--web` PKCE-with-localhost-callback variant of `auth login` (RFC 7636) —
  surface reserved, deferred to a follow-up.
- TypeScript-source migration of the CLI (currently authored in JS with
  colocated `.d.ts` files for the runtime SDK types). Tracked separately.
- Bazel + monorepo CI integration. Tracked separately.

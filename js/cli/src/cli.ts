#!/usr/bin/env node
// `serviceradar-cli` entry. Owns: top-level argv parse, group dispatch
// (auth / dashboard / doctor / version / help), and the help text. Each
// command's implementation lives in its own module under `src/`.

import {parseArgs} from "./args.js"
import {dispatchAuth} from "./auth/index.js"
import {dispatchAnsible} from "./ansible.js"
import {dispatchDashboard} from "./dashboard/index.js"
import {dispatchDevices} from "./devices/index.js"
import {doctorCommand, printVersion} from "./doctor.js"
import {dispatchAgent, dispatchCollector, dispatchEdge, dispatchNats} from "./edge/index.js"
import {dispatchNotifications} from "./notifications/index.js"
import {dispatchPack} from "./pack/index.js"
import {dispatchPlugin} from "./plugin/index.js"
import {dispatchSysmon} from "./sysmon.js"
import {describeError, ensureExtraCaCertificates} from "./tls_ca.js"

main().catch((error: any) => {
  console.error(describeError(error))
  process.exitCode = 1
})

async function main(): Promise<void> {
  ensureExtraCaCertificates()
  const argv = process.argv.slice(2)
  const [first = "help", ...rest] = argv

  if (first === "help" || first === "--help" || first === "-h") {
    printHelp()
    return
  }

  if (first === "--version" || first === "-v" || first === "version") {
    printVersion()
    return
  }

  if (first === "doctor") {
    return doctorCommand(parseArgs(rest))
  }

  if (first === "ansible") return dispatchAnsible(rest)

  if (first === "auth") {
    const [authSub = "help", ...authRest] = rest
    const options = parseArgs(authRest)
    return dispatchAuth(authSub, options)
  }

  if (first === "edge") {
    return dispatchEdge(rest)
  }

  if (first === "agent") {
    const [agentSub = "help", ...agentRest] = rest
    return dispatchAgent(agentSub, parseArgs(agentRest))
  }

  if (first === "collector") {
    const [collectorSub = "help", ...collectorRest] = rest
    return dispatchCollector(collectorSub, parseArgs(collectorRest))
  }

  if (first === "nats") {
    const [natsSub = "help", ...natsRest] = rest
    const positional = natsRest.filter((arg, index) => index === 0 && !arg.startsWith("-"))
    return dispatchNats(natsSub, positional, parseArgs(natsRest.slice(positional.length)))
  }

  if (first === "notifications") {
    const [notifySub = "help", ...notifyRest] = rest
    const options = parseArgs(notifyRest)
    return dispatchNotifications(notifySub, options, printHelp)
  }

  if (first === "devices") {
    const [devicesSub = "help", ...devicesRest] = rest
    const options = parseArgs(devicesRest)
    return dispatchDevices(devicesSub, options, printHelp)
  }

  if (first === "plugin") {
    const [pluginSub = "help", ...pluginRest] = rest
    const options = parseArgs(pluginRest)
    return dispatchPlugin(pluginSub, options, printHelp)
  }

  if (first === "pack") {
    const [packSub = "help", ...packRest] = rest
    const options = parseArgs(packRest)
    return dispatchPack(packSub, options, printHelp)
  }

  if (first === "sysmon") return dispatchSysmon(rest)

  if (first === "dashboard") {
    const [dashSub = "help", ...dashRest] = rest
    const options = parseArgs(dashRest)
    return dispatchDashboard(dashSub, options, printHelp)
  }

  // Backward-compat: top-level command routes to the `dashboard` group
  // so existing scripts that call `serviceradar-dashboard build` keep
  // working through the transitional alias bin.
  const options = parseArgs(rest)
  return dispatchDashboard(first, options, printHelp)
}

function printHelp(): void {
  console.log(`ServiceRadar CLI

Usage:
  serviceradar <group> <subcommand> [...flags]
  serviceradar-cli <group> <subcommand> [...flags]
  srcloud <group> <subcommand> [...flags]      (same CLI; see "Bin names" below)
  serviceradar-cli --version
  serviceradar-cli doctor

Groups:
  ansible     Review and launch AWX operations. See serviceradar-cli ansible help.
  auth        Authenticate against a ServiceRadar instance and manage stored credentials.
  dashboard   Author and operate ServiceRadar dashboard packages.
  devices     Read SNMP values, bulk import devices and cameras, and emit templates.
  pack        Validate, build, sign, and index ServiceRadar Solution Packs (.srpack).
  plugin         Author and publish ServiceRadar Wasm plugins.
  notifications  Configure notification routes against a ServiceRadar instance.
  edge        Edge onboarding: packages, sites (NATS leaf), and edge-host install helpers.
  agent       List enrolled agents.
  collector   Create, list, revoke, and download collector packages.
  sysmon      Manage Host Health profiles. See serviceradar-cli sysmon profile help.
  nats        Show the tenant's NATS account status.

Bin names:
  The package installs both \`serviceradar-cli\` and \`srcloud\`. The
  serviceradar-agent package ships /usr/local/bin/serviceradar-cli as an alias of
  srctl, which shadows this CLI when npm's global prefix is /usr/local. Use
  \`srcloud\` on edge hosts.

Top-level commands:
  --version   Print the installed @carverauto/serviceradar-cli version.
  doctor      Print runtime + project diagnostics (Node, npm, SDK, Vite, config path, auth state).

Common dashboard subcommands:
  serviceradar-cli dashboard init <name> [--template react-map|react-table|react-blank|blueprint] [--package-id com.example.foo] [--no-install]
  serviceradar-cli dashboard build [--config dashboard.config.mjs] [--out-dir dist] [--no-mobile-view]
  serviceradar-cli dashboard manifest [--config dashboard.config.mjs] [--out-dir dist] [--no-mobile-view]
  serviceradar-cli dashboard validate [--config dashboard.config.mjs]
  serviceradar-cli dashboard dev [--config dashboard.config.mjs] [--port 4177] [--no-hmr] [--no-build] [--open] [--mapbox-token pk.…]
  serviceradar-cli dashboard publish --instance <url> [--route <slug>] [--token <bearer>] [--enable] [--yes]
  serviceradar-cli dashboard import [--config dashboard.config.mjs] [--exec "command"]
  serviceradar-cli dashboard list   --instance <url> [--token <bearer>]
  serviceradar-cli dashboard status --instance <url> [--config dashboard.config.mjs] [--token <bearer>]

Notification subcommands:
  serviceradar-cli notifications ensure-k8s-alerts --instance <url> [--channel demo-discord] [--token <bearer>] [--fire-test | --clear-test]
    --fire-test opens a synthetic node incident; --clear-test resolves it once the Discord page has arrived. They cannot be combined.

Device subcommands:
  serviceradar-cli devices snmp --instance <url> --uid <device UID> [--page N] [--json]
  serviceradar-cli devices template [--format json|csv]
  serviceradar-cli devices import --instance <url> --file <cameras.json|cameras.csv> [--partition <slug>] [--dry-run] [--json] [--token <user-bound write/admin API token>]

Plugin subcommands:
  serviceradar-cli plugin init <name> [--template go|rust] [--plugin-id my-plugin] [--force]
  serviceradar-cli plugin validate [--manifest plugin.yaml] [--wasm plugin.wasm]
  serviceradar-cli plugin publish --instance <url> [--token <bearer>] [--wasm plugin.wasm] [--bundle path/to/bundle.zip] [--yes]
  serviceradar-cli plugin status --instance <url> --id <package-id>
  serviceradar-cli plugin assignments|secrets|rules|controllers <list|get|create|update|enable|disable> --instance <url>
  serviceradar-cli plugin apply --instance <url> --file playbooks/demo-plugins.yaml [--dry-run]

Solution Pack subcommands:
  serviceradar pack validate <dir-or-srpack> [--json]
  serviceradar pack build <dir> [-o <out.srpack>] [--refresh-files] [--write-manifest] [--json]
  serviceradar pack keygen [--out-dir <dir> | -o <prefix>] [--key-id <id>] [--force] [--json]
  serviceradar pack sign <file.srpack> --key <privkey> --key-id <id> [-o <file.srpack.sig>] [--signer <name>]
  serviceradar pack index <dir-or-packs...> [-o serviceradar-pack-index.json] [--repo <org/repo> --release-tag <vX.Y.Z> | --base-url <url>]

Edge onboarding subcommands (run \`serviceradar-cli edge help\` for every flag):
  serviceradar-cli agent list            --instance <url> [--json]
  serviceradar-cli edge package create   --instance <url> --label <name> [--component-type agent|gateway] [--gateway-id <id>] [--site <s>]
  serviceradar-cli edge package list|show|revoke|download
  serviceradar-cli edge site create      --instance <url> --name <name> [--slug <slug>]
  serviceradar-cli edge site list|show|bundle [--wait]
  serviceradar-cli edge hub status       --instance <url> [--json]
  serviceradar-cli collector create      --instance <url> --type flowgger|trapd|netflow|sflow|otel [--edge-site <id>]
  serviceradar-cli collector list|show|revoke|download
  serviceradar-cli nats account status   --instance <url>
  serviceradar-cli edge install agent --version <release> [--dry-run]   (as root; version required)
  serviceradar-cli edge install leaf  --site <id> --agent <uid> [--dry-run]   (deploys nats-leaf native add-on via API)
  serviceradar-cli edge install collector [--version <release>] [--dry-run]   (latest GitHub package when omitted)

Auth subcommands:
  serviceradar-cli auth login   --instance <url> [--scope "<scopes>"] [--no-browser] [--ca-file <pem>] [--token <existing-token>]
  serviceradar-cli auth status  [--instance <url>]
  serviceradar-cli auth logout  [--instance <url>]

Commands:
  init      Scaffold a new dashboard package from a template. Copies the
            chosen template, swizzles project name + identifier, runs npm
            install, and prints next steps. Templates: react-map (default —
            useDeckMap reference), react-table (frame-driven table),
            react-blank (minimum viable), blueprint (Palantir Blueprint v6 +
            scoped styles).
  build     Build renderer.js with SDK Vite defaults, write manifest, and copy samples.
            Runs validate first; refuses to write dist/ on validation failure.
            A \`mobile\` view in dashboard.config goes into the manifest as
            mobile_view. Servers that do not know that key refuse the package;
            build for them with --no-mobile-view.
  manifest  Compute renderer SHA256 and write dist/manifest.json.
  validate  Static check: dashboard.config.mjs shape, manifest required fields,
            samples.frames against declared data_frames, samples.settings against
            settings_schema, and the frames, fields and variables that the
            mobile view names. No build, no network.
  dev       Serve the dashboard against the SDK harness with HMR. Vite middleware
            mode imports the renderer entry directly so source edits remount the
            renderer without a page reload. Pass --no-hmr for the legacy build-once
            harness, --open to open the browser, --mapbox-token to override the
            sample-settings token. /mobile shows the mobile view at phone size,
            drawn from the sample frames.
  import    Verify manifest/artifact and optionally run a local import command.
  list      List dashboard packages installed on an instance. Prints manifest id,
            version, enabled state, and route per package. Requires
            dashboards.packages.view_all permission (not the publish scope).
  status    Compare the local project's declared version against what is installed
            on a given instance. Reports match/mismatch; a not-installed result
            is information, not an error.

Plugin commands:
  init      Scaffold a Wasm plugin project. Templates: go (default, builds with
            TinyGo against serviceradar-sdk-go) and rust (wasm32-wasip1 against
            serviceradar-sdk-rust).
  validate  Static check of plugin.yaml against the manifest contract, plus the
            built plugin.wasm if present. No build, no network.
  publish   Stage the built plugin on an instance and upload its bundle. The
            package lands staged; an administrator approves it before agents run
            it. Needs a token carrying the \`plugin.publish\` scope. Pass
            --bundle <zip> to publish directly from a Bazel-produced zip (it
            contains plugin.yaml and plugin.wasm); otherwise --wasm and the
            manifest are read from the project directory.
  status    Read a staged package back to see whether it has been approved, and
            which capabilities were approved.
  apply     Idempotent gitops apply of plugin assignments, credential secrets,
            credential rules, and Ansible controllers from a YAML playbook.
            Secret values are read from environment variables named in the
            playbook; they are never stored in git. Needs \`plugins.manage\`.
`)
}

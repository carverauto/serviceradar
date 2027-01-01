// `serviceradar-cli edge ...` dispatch + help.

import {parseArgs} from "../args.js"
import {dispatchEdgeHub} from "./hub.js"
import {dispatchEdgeInstall} from "./install.js"
import {dispatchEdgePackage} from "./packages.js"
import {dispatchEdgeSite} from "./sites.js"

export {dispatchAgent} from "./agents.js"
export {dispatchCollector, dispatchNats} from "./collectors.js"

export async function dispatchEdge(argv: string[]): Promise<void> {
  const [group = "help", sub = "help", ...rest] = argv
  if (group === "help" || group === "--help" || group === "-h") {
    printEdgeHelp()
    return
  }
  if (sub === "help" || sub === "--help" || sub === "-h") {
    printEdgeHelp()
    return
  }
  const options = parseArgs(rest)
  switch (group) {
    case "package":
      return dispatchEdgePackage(sub, options)
    case "site":
      return dispatchEdgeSite(sub, options)
    case "hub":
      return dispatchEdgeHub(sub, options)
    case "install":
      return dispatchEdgeInstall(sub, options)
    default:
      throw new Error(`unknown subcommand: edge ${group}\n\nRun \`serviceradar-cli edge help\` for usage.`)
  }
}

export function printEdgeHelp(): void {
  console.log(`Usage:
  Edge packages (agent/gateway onboarding):
    serviceradar-cli edge package create   --instance <url> --label <name> [--component-type agent|gateway|checker|sync]
                                           [--gateway-id <id>] [--site <partition>] [--security-mode mtls] [--json]
    serviceradar-cli edge package list     --instance <url> [--status <s>] [--component-type <t>] [--json]
    serviceradar-cli edge package show     <id> --instance <url> [--json]
    serviceradar-cli edge package revoke   <id> --instance <url> [--reason <text>] [--json]
    serviceradar-cli edge package download <id> --instance <url> --token <onboarding-token> [-o file]

  Package security uses mtls.

  Edge sites (local NATS leaf per site):
    serviceradar-cli edge site create --instance <url> --name <name> [--slug <slug>] [--json]
    serviceradar-cli edge site list   --instance <url> [--json]
    serviceradar-cli edge site show   <id> --instance <url> [--json]
    serviceradar-cli edge site bundle <id> --instance <url> [-o file] [--wait] [--timeout 600] [--interval 5]

  Hub certificate authorization readiness:
    serviceradar-cli edge hub status  --instance <url> [--json]

  Edge host install helpers (--dry-run prints the plan):
    serviceradar-cli edge install agent     --instance <url> --package <id> --token <onboarding-token> --token-public-key <key> --version <release>
    serviceradar-cli edge install leaf      --instance <url> --site <id> --agent <agent-uid> [--addon-package-id <id>] [--store-dir <path>] [--local-listen <addr>] [--monitor-listen <addr>] [--jetstream-max-memory <size>] [--jetstream-max-file <size>] [--upstream-url <url>] [--account <name>] [--json] [--dry-run]
    serviceradar-cli edge install collector --instance <url> --id <id> [--version <release>]
      common: [--format rpm|deb] [--arch x86_64|aarch64] [--release-base-url <url>] [--release-api-url <url>] [--server-hosts <dns,ip,...>] [--dry-run]

Every command except \`package download\`, \`install agent\` and \`collector download\`
needs a CLI token carrying the edge.manage scope (\`serviceradar-cli auth login\`
requests it by default). \`edge install leaf\` deploys the \`nats-leaf\` native
add-on through the control plane API (no root or OS package install required;
the standalone OS package is retired) and requires an operator bearer carrying
settings.edge.manage and settings.plugins.manage. Collector install helpers take
an explicit operator bearer through --api-token. Agent installation uses --token
for its onboarding token. --server-hosts declares DNS names or IP addresses
that the deployment authority must approve for the component server certificate.

\`edge package download\` marks the package delivered: its token cannot then be
used by \`edge install agent\`. Use one or the other.

--instance can also come from SERVICERADAR_INSTANCE. --version pins a GitHub
release (e.g. 1.4.81). It is required for \`edge install agent\`. Collector
installs omit it to download the matching package from the latest release.
Collector installation requires an enrolled, running host agent and an operator
CLI login. The agent generates private keys locally, installs certificates, and
activates the service. One component owns each fixed host service; log protocols
share log-collector, and flow protocols share flow-collector. Existing ingestion
settings are preserved; TOML comments may be reformatted. A collector assigned
to a managed local leaf keeps ingesting with its last verified policy during a
WAN outage; the policy is reported as stale.`)
}

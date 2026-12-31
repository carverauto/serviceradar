import { defineDashboardConfig } from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "com.serviceradar.datacenter-power-netmap",
    name: "Datacentre Power NetMap",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Dark-mode end-to-end utility meter -> UPS -> ATS -> busway -> RPP -> PDU -> rack outlet power distribution flow map.",
    capabilities: ["srql.execute"],
    data_frames: [
      {
        id: "power_topology",
        query: "in:power_topology",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "power_metrics",
        query: "in:power_metrics time:last_1h",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "power_accounts",
        query: "in:power_billing_accounts status:active",
        encoding: "json_rows",
        required: false,
      },
    ],
    renderer: {
      kind: "browser_module",
      interface_version: "dashboard-browser-module-v1",
      entrypoint: "mountDashboard",
      trust: "trusted",
    },
  },
  renderer: {
    entry: "src/main.jsx",
  },
  samples: {
    frames: "fixtures/synthetic.json",
  },
})

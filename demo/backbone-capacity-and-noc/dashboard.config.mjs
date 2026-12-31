import { defineDashboardConfig } from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "com.serviceradar.backbone-capacity-and-noc",
    name: "Backbone Capacity & NOC Wallboard",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Aggregated multi-port backbone capacity, dual-axis traffic/errors, 95th-percentile billing overages, and sensor arc gauges.",
    capabilities: ["srql.execute"],
    data_frames: [
      {
        id: "billing_accounts",
        query: "in:billing_accounts status:active",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "billing_overages",
        query: "in:billing_periods overage_bps:>0 sort:overage_bps:desc",
        encoding: "json_rows",
        required: true,
      },
      {
        id: "interfaces",
        query: "in:interfaces time:last_1h",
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

import {defineDashboardConfig} from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "io.serviceradar.asterisk-pbx-dashboard",
    name: "Asterisk PBX Monitoring",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Monitor Asterisk PBX SIP signaling probes, RTT latency trends, transport status codes, and ARI endpoint availability.",
    capabilities: [
      "srql.execute",
      "dashboard.preferences.read",
      "dashboard.preferences.write",
    ],
    data_frames: [
      {
        id: "probe_health",
        query:
          'in:timeseries_metrics metric_name:"asterisk.probe.up" time:last_1h sort:timestamp:desc limit:200',
        encoding: "json_rows",
        limit: 200,
        required: true,
        fields: [
          "timestamp",
          "metric_name",
          "metric_type",
          "uid",
          "target_device_ip",
          "value",
          "unit",
          "tags",
          "metadata",
        ],
      },
      {
        id: "sip_rtt",
        query:
          'in:timeseries_metrics metric_name:"asterisk.sip.rtt_ms" time:last_1h sort:timestamp:desc limit:200',
        encoding: "json_rows",
        limit: 200,
        required: true,
        fields: [
          "timestamp",
          "metric_name",
          "metric_type",
          "uid",
          "target_device_ip",
          "value",
          "unit",
          "tags",
          "metadata",
        ],
      },
      {
        id: "ari_endpoints",
        query:
          'in:timeseries_metrics metric_name:"asterisk.ari.endpoints_online" time:last_1h sort:timestamp:desc limit:200',
        encoding: "json_rows",
        limit: 200,
        required: false,
        fields: [
          "timestamp",
          "metric_name",
          "metric_type",
          "uid",
          "target_device_ip",
          "value",
          "unit",
          "tags",
          "metadata",
        ],
      },
      {
        id: "ari_endpoints_total",
        query:
          'in:timeseries_metrics metric_name:"asterisk.ari.endpoints_total" time:last_1h sort:timestamp:desc limit:200',
        encoding: "json_rows",
        limit: 200,
        required: false,
        fields: [
          "timestamp",
          "metric_name",
          "metric_type",
          "uid",
          "target_device_ip",
          "value",
          "unit",
          "tags",
          "metadata",
        ],
      },
    ],
    settings_schema: {
      type: "object",
      properties: {
        sip_rtt_warn_ms: {
          type: "number",
          title: "SIP RTT warning threshold (ms)",
          default: 150,
          minimum: 10,
          maximum: 5000,
        },
        sip_rtt_crit_ms: {
          type: "number",
          title: "SIP RTT critical threshold (ms)",
          default: 500,
          minimum: 20,
          maximum: 8000,
        },
      },
    },
    renderer: {
      kind: "browser_module",
      interface_version: "dashboard-browser-module-v1",
      artifact: "renderer.js",
      entrypoint: "mountDashboard",
      trust: "trusted",
    },
  },
  renderer: {
    entry: "src/main.jsx",
    minify: true,
  },
  samples: {
    frames: "sample-frames.json",
    settings: "sample-settings.json",
  },
})

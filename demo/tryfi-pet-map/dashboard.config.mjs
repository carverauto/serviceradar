import {defineDashboardConfig} from "@carverauto/serviceradar-dashboard-sdk/config"

export default defineDashboardConfig({
  manifest: {
    id: "io.serviceradar.tryfi-pet-map",
    name: "TryFi Pet Map & Geofences",
    version: "0.1.0",
    vendor: "ServiceRadar",
    description:
      "Interactive Mapbox and deck.gl map of TryFi GPS collars, allowed geofence zones, recent walk trails, charging bases, and breach alerts.",
    capabilities: ["srql.execute", "map.basemap.read"],
    data_frames: [
      {
        id: "pet_locations",
        query: "in:timeseries_metrics metric_name:\"tryfi.pet.in_allowed_zone\" time:last_1h sort:timestamp:desc limit:200",
        encoding: "json_rows",
        limit: 200,
        required: true,
        coordinates: {longitude: "longitude", latitude: "latitude"},
      },
      {
        id: "pet_battery",
        query: "in:timeseries_metrics metric_name:\"tryfi.pet.battery_percent\" time:last_1h sort:timestamp:desc limit:200",
        encoding: "json_rows",
        limit: 200,
        required: false,
      },
      {
        id: "pet_steps",
        query: "in:timeseries_metrics metric_name:\"tryfi.pet.daily_steps\" time:last_1h sort:timestamp:desc limit:200",
        encoding: "json_rows",
        limit: 200,
        required: false,
      },
      {
        id: "pet_lost_mode",
        query: "in:timeseries_metrics metric_name:\"tryfi.pet.lost_mode\" time:last_1h sort:timestamp:desc limit:200",
        encoding: "json_rows",
        limit: 200,
        required: false,
      },
      {
        id: "pet_distance_outside",
        query: "in:timeseries_metrics metric_name:\"tryfi.pet.distance_outside_zone_m\" time:last_1h sort:timestamp:desc limit:200",
        encoding: "json_rows",
        limit: 200,
        required: false,
      },
      {
        id: "pet_error_radius",
        query: "in:timeseries_metrics metric_name:\"tryfi.pet.error_radius_m\" time:last_1h sort:timestamp:desc limit:200",
        encoding: "json_rows",
        limit: 200,
        required: false,
      },
      {
        id: "base_stations",
        query: "in:timeseries_metrics metric_name:\"tryfi.base.online\" time:last_1h sort:timestamp:desc limit:100",
        encoding: "json_rows",
        limit: 100,
        required: false,
        coordinates: {longitude: "longitude", latitude: "latitude"},
      },
    ],
    settings_schema: {
      type: "object",
      properties: {
        allowed_zones: {
          type: "string",
          title: "Allowed Geofence Zones (JSON)",
          description:
            "JSON array of allowed zones ({id, name, polygon: [[lon, lat], ...]} or {id, name, center_lat, center_lon, radius_m}).",
          default: "[]",
        },
        default_center_lat: {
          type: "number",
          title: "Default Center Latitude",
          description: "Initial map center latitude when no pet locations are available.",
          default: 37.7749,
          minimum: -90,
          maximum: 90,
        },
        default_center_lon: {
          type: "number",
          title: "Default Center Longitude",
          description: "Initial map center longitude when no pet locations are available.",
          default: -122.4194,
          minimum: -180,
          maximum: 180,
        },
        default_zoom: {
          type: "number",
          title: "Default Zoom",
          description: "Initial map zoom level.",
          default: 15,
          minimum: 1,
          maximum: 22,
        },
        low_battery_warn_pct: {
          type: "number",
          title: "Low Battery Warning (%)",
          description: "Highlight collar markers in amber when battery is at or below this threshold.",
          default: 20,
          minimum: 1,
          maximum: 100,
        },
      },
      additionalProperties: true,
    },
    renderer: {
      kind: "browser_module",
      interface_version: "dashboard-browser-module-v1",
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

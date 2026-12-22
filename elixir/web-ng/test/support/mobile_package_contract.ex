defmodule ServiceRadarWebNGWeb.MobilePackageContract do
  @moduledoc "The package answers of `MobileContract`: an invented map of terminals with its own mobile view."

  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadarWebNG.Dashboards.LayerData
  alias ServiceRadarWebNGWeb.Api.MobileDashboardJSON
  alias ServiceRadarWebNGWeb.Api.MobilePackage
  alias ServiceRadarWebNGWeb.Api.MobilePanelJSON

  @points %{
    "id" => "sites",
    "type" => "scatterplot",
    "frame" => "sites",
    "where" => %{"region" => "$region"},
    "position" => ["longitude", "latitude"],
    "radius_field" => "ap_count",
    "fill_color_field" => "status",
    "fill_color_map" => %{"up" => "ok", "down" => %{"light" => "#b00020", "dark" => "#ff8a80"}},
    "cluster" => %{"aggregate_fields" => ["down_count"]},
    "sheet" => %{
      "title_field" => "name",
      "fields" => ["site_code", "ap_count", "down_count"],
      "link" => %{"type" => "device", "field" => "device_uid"}
    }
  }

  @names %{
    "id" => "names",
    "type" => "text",
    "frame" => "sites",
    "where" => %{"region" => "$region"},
    "position" => ["longitude", "latitude"],
    "text_field" => "name",
    "min_zoom" => 8
  }

  @links %{
    "id" => "links",
    "type" => "line",
    "frame" => "links",
    "source_position" => ["a_longitude", "a_latitude"],
    "target_position" => ["b_longitude", "b_latitude"]
  }

  @manifest %{
    "schema_version" => 1,
    "id" => "com.example.terminal-map",
    "name" => "Terminal map",
    "version" => "1.0.0",
    "vendor" => "Example Corp",
    "renderer" => %{
      "kind" => "browser_module",
      "interface_version" => "dashboard-browser-module-v1",
      "artifact" => "renderer.js",
      "sha256" => String.duplicate("a", 64),
      "trust" => "trusted"
    },
    "capabilities" => ["srql.execute", "map.deck.render"],
    "settings_schema" => %{"type" => "object", "properties" => %{"region" => %{"type" => "string"}}},
    "data_frames" => [
      %{
        "id" => "sites",
        "query" => "in:wifi_sites",
        "encoding" => "arrow_ipc",
        "limit" => 2000,
        "refresh_interval_ms" => 60_000
      },
      %{"id" => "links", "query" => "in:site_links", "encoding" => "json_rows", "limit" => 500}
    ],
    "mobile_view" => %{
      "version" => 1,
      "variables" => %{
        "region" => %{"label" => "Region", "options" => ["north", "south"], "default" => ""}
      },
      "default_time_range" => "last_24h",
      "panels" => [
        %{
          "title" => "Sites",
          "visual_type" => "map",
          "layers" => [@points, @names, @links],
          "fit" => false,
          "view" => %{"longitude" => -87.9, "latitude" => 41.98, "zoom" => 4.5},
          "layout" => %{"x" => 0, "y" => 0, "w" => 12, "h" => 8}
        },
        %{
          "title" => "Sites by status",
          "visual_type" => "table",
          "frame" => "sites",
          "where" => %{"region" => "$region"},
          "layout" => %{"x" => 0, "y" => 8, "w" => 12, "h" => 6}
        }
      ]
    }
  }

  # A decimal column of the database arrives as text, and one site has no position yet.
  @rows [
    %{
      "site_code" => "SITE01",
      "name" => "Terminal A",
      "longitude" => "-87.9073",
      "latitude" => "41.9742",
      "status" => "up",
      "ap_count" => 42,
      "down_count" => 0,
      "device_uid" => "device-01"
    },
    %{
      "site_code" => "SITE02",
      "name" => "Terminal B",
      "longitude" => "-104.6737",
      "latitude" => "39.8561",
      "status" => "down",
      "ap_count" => 17,
      "down_count" => 5,
      "device_uid" => nil
    },
    %{"site_code" => "SITE03", "name" => "Terminal C", "longitude" => nil, "latitude" => nil, "status" => "up"}
  ]

  def document("dashboard_package.json") do
    path = [%{id: "00000000-0000-4000-8000-0000000000f1", name: "SITE01"}]
    folder_id = List.last(path).id
    favorites = MapSet.new(package: "terminal-map")
    MobileDashboardJSON.package_definition(MobilePackage.build(instance(folder_id)), path, favorites, nil)
  end

  def document("panel_map.json") do
    [%{panel: panel, stored: stored} | _] = MobilePackage.build(instance(nil)).panels
    MobilePanelJSON.map(panel, stored, ~U[2026-06-12 12:00:05Z])
  end

  @doc "The Arrow file in `contracts/mobile/<name>`: the rows of a layer of `panel_map.json`."
  def file("layer_sites.arrow") do
    {:ok, %{arrow: arrow, unplaced: 1}} = LayerData.encode(%{rows: @rows, truncated: false}, @points)
    arrow
  end

  def manifest, do: @manifest

  def instance(folder_id) do
    %DashboardInstance{
      name: "Terminal map",
      route_slug: "terminal-map",
      folder_id: folder_id,
      settings: %{},
      dashboard_package: %DashboardPackage{
        name: "Terminal map",
        description: "Live map of the terminals",
        status: :enabled,
        verification_status: "verified",
        manifest: @manifest,
        data_frames: @manifest["data_frames"]
      }
    }
  end
end

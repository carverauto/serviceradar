defmodule ServiceRadarWebNGWeb.MobileDashboardContract do
  @moduledoc "The dashboard answers of `MobileContract`, over an invented catalog of terminal walls."

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadarWebNG.Dashboards.Authored.Visuals
  alias ServiceRadarWebNGWeb.Api.MobileDashboardJSON
  alias ServiceRadarWebNGWeb.Api.MobilePanelJSON
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables

  @site %{id: "00000000-0000-4000-8000-0000000000f1", name: "SITE01"}
  @hall %{id: "00000000-0000-4000-8000-0000000000f2", name: "Hall A"}
  @gates %{id: "00000000-0000-4000-8000-0000000000f3", name: "Gates"}
  @paths %{@site.id => [@site], @hall.id => [@site, @hall]}

  @overview "00000000-0000-4000-8000-000000000002"
  @template "00000000-0000-4000-8000-000000000003"
  @panel_ids %{
    line: "00000000-0000-4000-8000-0000000000a1",
    heatmap: "00000000-0000-4000-8000-0000000000a2"
  }
  @favorites MapSet.new(authored: @overview, package: "terminal-map")

  def document("dashboards_root.json") do
    level = %{
      folder: nil,
      breadcrumbs: [],
      folders: page([folder(@site, nil)]),
      authored: page([template(nil)]),
      packages: page([package(nil)]),
      templates: page([])
    }

    favorites = %{authored: page([overview()]), packages: page([package(nil)])}
    MobileDashboardJSON.level(level, favorites, context())
  end

  def document("dashboards_folder.json") do
    level = %{
      folder: folder(@hall, @site.id),
      breadcrumbs: [@site, @hall],
      folders: page([folder(@gates, @hall.id)]),
      authored: page([overview()], true),
      packages: page([]),
      templates: page([template(@site.id)])
    }

    MobileDashboardJSON.level(level, nil, context())
  end

  def document("dashboards_search.json") do
    result = %{
      folders: page([folder(@hall, @site.id)]),
      authored: page([overview()]),
      packages: page([package(@site.id)])
    }

    MobileDashboardJSON.search(result, context())
  end

  # A template opened at a folder, whose values replace the template's defaults.
  # Its last panel has a type that no app version knows.
  def document("dashboard.json") do
    dashboard = %{
      template(@site.id)
      | variables: %{
          "site" => %{"label" => "Site", "options" => ["SITE01", "SITE02"], "default" => "SITE02"},
          "minimum" => %{"label" => "Minimum online", "type" => "integer", "default" => "3"}
        },
        resolved_folder_variables: %{"site" => "SITE01", "hall" => "A"}
    }

    opened = %{
      dashboard: dashboard,
      panels: [
        panel(:stat, title: "Devices online", layout: %{"x" => 0, "y" => 0, "w" => 4, "h" => 4}),
        panel(:line,
          title: "Traffic",
          layout: %{"x" => 4, "y" => 0, "w" => 8, "h" => 4},
          refresh_interval_seconds: 60
        ),
        panel(:heatmap, title: "Busy hours", layout: %{"x" => 0, "y" => 4, "w" => 12, "h" => 6})
      ],
      variables: DashboardVariables.list(dashboard),
      folder_context: %{folder_id: @hall.id, path: @paths[@hall.id], template_at?: true}
    }

    MobileDashboardJSON.definition(opened, MapSet.new())
  end

  def document("panel_value.json") do
    trend =
      answer([
        %{"timestamp" => "2026-06-12T11:00:00Z", "value" => 38},
        %{"timestamp" => "2026-06-12T10:00:00Z", "value" => 40},
        %{"timestamp" => "2026-06-12T12:00:00Z", "value" => 42}
      ])

    :stat
    |> panel(data_binding: %{"value_field" => "value"}, display_config: %{"label" => "Devices online"})
    |> show(answer([%{"value" => 42}]), trend)
  end

  def document("panel_gauge.json") do
    :gauge
    |> panel(
      data_binding: %{"value_field" => "used", "denominator_field" => "size"},
      display_config: %{
        "label" => "Disk used",
        "thresholds" => [%{"value" => 70, "tone" => "warning"}, %{"value" => 90, "tone" => "error"}]
      }
    )
    |> show(answer([%{"used" => 760, "size" => 1000}]))
  end

  def document("panel_availability.json") do
    :availability
    |> panel(srql_query: "in:devices", data_binding: %{"value_field" => "count", "label_field" => "is_available"})
    |> show(answer([%{"is_available" => true, "count" => 9}, %{"is_available" => false, "count" => 3}]))
  end

  def document("panel_series.json") do
    :area
    |> panel(data_binding: %{"value_field" => "bits_in"}, display_config: %{"unit" => "Mbps"})
    |> show(
      answer([
        %{"timestamp" => ~U[2026-06-12 11:00:00Z], "bits_in" => nil},
        %{"timestamp" => ~U[2026-06-12 12:00:00Z], "bits_in" => 81.25},
        %{"timestamp" => ~U[2026-06-12 10:00:00Z], "bits_in" => 64}
      ])
    )
  end

  def document("panel_categories.json") do
    :bar
    |> panel(data_binding: %{"label_field" => "type", "value_field" => "count"})
    |> show(answer([%{"type" => "router", "count" => 12}, %{"type" => "switch", "count" => 30}]))
  end

  def document("panel_status_list.json") do
    :status_list
    |> panel(data_binding: %{"label_field" => "hostname", "status_field" => "status", "value_field" => "message"})
    |> show(
      answer([
        %{"hostname" => "host01.example.com", "status" => "ok", "message" => nil},
        %{"hostname" => "host02.example.com", "status" => "degraded", "message" => "High latency"},
        %{"hostname" => "host03.example.com", "status" => "down", "message" => "No answer"},
        %{"hostname" => "host04.example.com", "status" => "maintenance", "message" => nil}
      ])
    )
  end

  # The query has more rows than a table shows.
  def document("panel_table.json") do
    rows = [
      %{
        "hostname" => "host01.example.com",
        "ip" => "192.0.2.10",
        "ports" => 48,
        "managed" => true,
        "last_seen" => ~U[2026-06-12 12:00:00Z],
        "tags" => %{"hall" => "A"},
        "roles" => ["access"]
      },
      %{
        "hostname" => "host02.example.com",
        "ip" => "198.51.100.20",
        "ports" => nil,
        "managed" => false,
        "last_seen" => nil,
        "tags" => nil,
        "roles" => nil
      }
    ]

    result = answer(rows ++ List.duplicate(List.last(rows), 99))
    answer = :table |> panel([]) |> show(result)
    update_in(answer, [:data, :rows], &Enum.take(&1, 2))
  end

  def document("panel_pivot.json") do
    :pivot
    |> panel(data_binding: %{"row_field" => "site", "column_field" => "status", "value_field" => "count"})
    |> show(
      answer([
        %{"site" => "SITE01", "status" => "up", "count" => 40},
        %{"site" => "SITE01", "status" => "down", "count" => 2},
        %{"site" => "SITE02", "status" => "up", "count" => 17}
      ])
    )
  end

  def document("panel_error.json"), do: :line |> panel([]) |> show({:error, :starrocks_required})

  defp show(panel, result, trend \\ nil), do: MobilePanelJSON.panel(panel, result, trend, ~U[2026-06-12 12:00:05Z])

  defp answer(rows), do: {:ok, %{rows: rows, fields: Visuals.infer_fields(rows)}}

  defp panel(type, attrs) do
    struct!(
      %DashboardPanel{
        id: Map.get(@panel_ids, type, "00000000-0000-4000-8000-0000000000a0"),
        title: "Panel",
        srql_query: "in:devices",
        visual_type: type,
        data_binding: %{},
        display_config: %{},
        visual_config: %{},
        position: 0
      },
      attrs
    )
  end

  defp overview do
    %AuthoredDashboard{
      id: @overview,
      title: "SITE01 overview",
      slug: "site01-overview",
      description: "Devices and traffic of SITE01",
      folder_template: false,
      folder_id: @hall.id
    }
  end

  defp template(folder_id) do
    %AuthoredDashboard{
      id: @template,
      title: "Hall wall",
      slug: "hall-wall",
      description: nil,
      folder_template: true,
      folder_id: folder_id
    }
  end

  defp package(folder_id) do
    %DashboardInstance{
      name: "Terminal map",
      route_slug: "terminal-map",
      folder_id: folder_id,
      dashboard_package: %DashboardPackage{name: "Terminal map", description: "Live map of the terminals"}
    }
  end

  defp folder(%{id: id, name: name}, parent_id), do: %Folder{id: id, name: name, parent_id: parent_id}
  defp page(entries, more? \\ false), do: %{entries: entries, page: 0, more?: more?}
  defp context, do: %{paths: @paths, favorites: @favorites}
end

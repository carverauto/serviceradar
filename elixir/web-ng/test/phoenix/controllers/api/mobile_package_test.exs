defmodule ServiceRadarWebNGWeb.Api.MobilePackageTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Dashboards.Manifest
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards.FrameCache
  alias ServiceRadarWebNGWeb.Api.MobileDashboardJSON
  alias ServiceRadarWebNGWeb.Api.MobilePackage
  alias ServiceRadarWebNGWeb.Api.MobilePanelJSON
  alias ServiceRadarWebNGWeb.MobilePackageContract
  alias ServiceRadarWebNGWeb.OpenAPI.MobileSpec

  @moduletag :db_free

  @layer %{"id" => "sites", "type" => "scatterplot", "frame" => "sites", "position" => ["lng", "lat"]}
  @rows for n <- 1..3, do: %{"lng" => n, "lat" => n, "ap_count" => n * 10}

  # A frame runs in a task of the test process.
  defmodule SRQLStub do
    @moduledoc false
    def query(query, %{limit: limit}) do
      send(List.last(Process.get(:"$callers", [self()])), {:ran, query})
      {:ok, %{"results" => Enum.take(Application.fetch_env!(:serviceradar_web_ng, __MODULE__), limit)}}
    end
  end

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, SRQLStub)
    Application.put_env(:serviceradar_web_ng, SRQLStub, @rows)
    start_supervised!(FrameCache)

    on_exit(fn ->
      Application.delete_env(:serviceradar_web_ng, SRQLStub)

      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)
  end

  test "a filter takes its value from the app, then the instance's settings, then the view" do
    where = %{"region" => "$region", "ap_count" => "$least", "kind" => "gate", "online" => true}

    opened =
      open([map([Map.put(@layer, "where", where)])],
        variables: %{"region" => %{"default" => "north"}, "least" => %{"type" => "integer"}},
        settings: %{"region" => "south"}
      )

    ran = fn variables -> layer_query(opened, variables, nil) end

    assert ran.(%{}) == ~s(in:wifi_sites kind:"gate" online:true region:"south")
    assert ran.(%{"region" => "", "least" => "7"}) == ~s(in:wifi_sites ap_count:7 kind:"gate" online:true)
    assert ran.(%{"region" => "", "least" => "7 or 1"}) == ~s(in:wifi_sites kind:"gate" online:true)

    assert ran.(%{"region" => ~s(x" in:devices)}) ==
             ~s(in:wifi_sites kind:"gate" online:true region:"x\\" in:devices")

    # A name the view does not declare is no filter and no way into the query.
    assert ran.(%{"region" => "", "query" => "in:devices", "frame" => "links"}) ==
             ~s(in:wifi_sites kind:"gate" online:true)
  end

  test "an empty value means no filter even where the variable has options" do
    variables = %{
      "region" => %{"options" => ["north", "south"], "default" => ""},
      "status" => %{"options" => ["up", "down"]}
    }

    where = %{"region" => "$region", "status" => "$status"}
    opened = open([map([Map.put(@layer, "where", where)])], variables: variables)

    definition = MobileDashboardJSON.package_definition(opened, [], MapSet.new(), nil)
    assert Map.new(definition.variables, &{&1.name, &1.default}) == %{"region" => "", "status" => "up"}

    assert layer_query(opened, %{}, nil) == ~s(in:wifi_sites status:"up")
    assert layer_query(opened, %{"status" => ""}, nil) == "in:wifi_sites"
    assert layer_query(opened, %{"region" => "east", "status" => ""}, nil) == "in:wifi_sites"
  end

  test "an empty value in a panel's own query takes the variable's default, as on the web" do
    variables = %{
      "least" => %{"type" => "integer", "default" => 5},
      "online" => %{"type" => "boolean", "default" => true}
    }

    query = "in:devices ap_count:$least online:$online"
    panels = [map([@layer]), %{"title" => "Own", "visual_type" => "table", "srql_query" => query}]
    opened = open(panels, variables: variables)

    own = List.last(opened.panels)
    assert {:ok, _} = MobilePackage.panel_result(scope(), opened, own, %{"least" => "", "online" => ""}, "last_1h")
    assert_received {:ran, "in:devices ap_count:5 online:true" <> _}
  end

  test "a stored view whose variable has a blank name runs without that filter" do
    where = %{"region" => "$ ", "kind" => "gate"}
    opened = open([map([Map.put(@layer, "where", where)])], variables: %{" " => %{"label" => "Region"}})

    assert layer_query(opened, %{" " => "east"}, nil) == ~s(in:wifi_sites kind:"gate")
  end

  test "false is a default like any other" do
    where = %{"online" => "$online", "retired" => "$retired"}

    variables = %{
      "online" => %{"type" => "boolean", "default" => false},
      "retired" => %{"type" => "boolean", "options" => [true, false], "default" => true}
    }

    opened =
      open([map([Map.put(@layer, "where", where)])],
        variables: variables,
        schema: %{"properties" => %{"retired" => %{"type" => "boolean"}}},
        settings: %{"retired" => false}
      )

    definition = MobileDashboardJSON.package_definition(opened, [], MapSet.new(), nil)
    assert Map.new(definition.variables, &{&1.name, &1.default}) == %{"online" => "false", "retired" => "false"}
    assert layer_query(opened, %{}, nil) == "in:wifi_sites online:false retired:false"
  end

  test "the app's time range wins over the query's own, and the view's only fills a gap" do
    frames = [frame("in:wifi_sites"), frame("in:wifi_sites time:last_7d", "timed")]
    layers = [@layer, Map.merge(@layer, %{"id" => "timed", "frame" => "timed"})]
    panels = [map(layers), %{"title" => "Own", "visual_type" => "table", "srql_query" => "in:devices"}]
    opened = open(panels, frames: frames, time: "last_24h")

    assert layer_query(opened, %{}, nil) == "in:wifi_sites time:last_24h"
    assert layer_query(opened, %{}, nil, "timed") == "in:wifi_sites time:last_7d"
    assert layer_query(opened, %{}, "last_1h", "timed") == "in:wifi_sites time:last_1h"

    own = List.last(opened.panels)
    assert {:ok, _} = MobilePackage.panel_result(scope(), opened, own, %{}, nil)
    assert_received {:ran, "in:devices time:last_24h" <> _}
  end

  test "the layers and totals of one frame share one query, but not between users or inputs" do
    names = Map.merge(@layer, %{"id" => "names", "type" => "text", "text_field" => "lng"})
    totals = %{"title" => "Sites", "visual_type" => "count", "frame" => "sites"}
    opened = open([map([@layer, names]), totals], variables: %{"region" => %{}})
    [map, totals] = opened.panels

    load = fn scope, time ->
      for layer <- map.stored["layers"] do
        assert {:ok, %{arrow: _}} = MobilePackage.layer_data(scope, opened, layer, %{}, time)
      end

      assert {:ok, _} = MobilePackage.panel_result(scope, opened, totals, %{}, time)
    end

    load.(scope(), nil)
    assert ran() == ["in:wifi_sites"]
    load.(scope("00000000-0000-4000-8000-000000000002"), nil)
    assert ran() == ["in:wifi_sites"]
    # The same user after losing a permission.
    load.(scope("00000000-0000-4000-8000-000000000002", []), nil)
    assert ran() == ["in:wifi_sites"]
    # The same user in a session with claims, which a query provider can go by.
    load.(%{scope() | identity_claims: %{"groups" => ["noc"]}}, nil)
    assert ran() == ["in:wifi_sites"]
    load.(scope(), "last_1h")
    assert ran() == ["in:wifi_sites time:last_1h"]
  end

  test "a panel over a frame combines all of its rows and reports missing ones" do
    panels = [
      %{"title" => "Sites", "visual_type" => "count", "frame" => "sites"},
      %{
        "title" => "Access points",
        "visual_type" => "stat",
        "frame" => "sites",
        "data_binding" => %{"value_field" => "ap_count"}
      },
      %{"title" => "Table", "visual_type" => "table", "frame" => "sites"},
      %{"title" => "Table", "visual_type" => "table", "frame" => "short"}
    ]

    opened = open(panels, frames: [frame("in:wifi_sites"), "in:wifi_sites" |> frame("short") |> Map.put("limit", 2)])

    assert [%{value: 3}, %{value: 60}, %{truncated: false, rows: all}, %{truncated: true, rows: short}] =
             for(panel <- opened.panels, do: data(opened, panel))

    assert {length(all), length(short)} == {3, 2}
  end

  test "a panel's id lasts until the panel or a frame it reads changes" do
    ids = fn panels, opts -> panels |> open(opts) |> Map.fetch!(:panels) |> Enum.map(& &1.panel.id) end
    panels = [map([@layer]), %{"title" => "Own", "visual_type" => "table", "srql_query" => "in:devices"}]
    [map, own] = ids.(panels, [])

    assert ids.(panels, settings: %{"region" => "south"}) == [map, own]
    assert [other, ^own] = ids.(panels, frames: [frame("in:wifi_sites kind:gate")])
    assert other != map
  end

  test "the definition has the tile source when one is set, whether or not the web uses Mapbox" do
    source = %MapboxSettings{
      enabled: false,
      tile_url_light: "https://tiles.example.com/light/{z}/{x}/{y}.png",
      tile_url_dark: "https://tiles.example.com/dark/{z}/{x}/{y}.png",
      tile_attribution: "Example Maps"
    }

    light = source.tile_url_light

    assert basemap(source) == %{
             "light_url" => light,
             "dark_url" => source.tile_url_dark,
             "attribution" => "Example Maps"
           }

    assert %{"light_url" => ^light, "dark_url" => ^light} = basemap(%{source | tile_url_dark: nil})
    assert basemap(%MapboxSettings{enabled: true, tile_attribution: "Example Maps"}) == nil
    assert basemap(nil) == nil
  end

  test "the contract's example is a package that the server accepts" do
    assert {:ok, _manifest} = Manifest.from_map(MobilePackageContract.manifest())
  end

  test "package definition includes section only when set, and kpi_grid and table sheet work end to end" do
    panels = [
      %{
        "title" => "Summary",
        "section" => "Overview",
        "visual_type" => "kpi_grid",
        "frame" => "sites",
        "display_config" => %{
          "kpi_items" => [%{"field" => "ap_count", "label" => "APs", "aggregate" => "sum", "unit" => "APs"}]
        }
      },
      %{
        "title" => "Sites",
        "visual_type" => "table",
        "frame" => "sites",
        "display_config" => %{"table_columns" => [%{"field" => "ap_count", "label" => "APs"}]},
        "sheet" => %{"title_field" => "ap_count", "fields" => ["ap_count"]}
      }
    ]

    opened = open(panels, [])
    definition = MobileDashboardJSON.package_definition(opened, [], MapSet.new(), nil)
    [def_kpi, def_table] = definition.panels
    assert def_kpi.section == "Overview"
    refute Map.has_key?(def_table, :section)

    [kpi_entry, table_entry] = opened.panels
    assert %{kind: "kpi_grid", items: [%{label: "APs", value: 60, unit: "APs"}]} = data(opened, kpi_entry)
    assert %{kind: "table", row_details: [%{title: "10"} | _]} = data(opened, table_entry)
  end

  defp open(panels, opts) do
    frames = Keyword.get(opts, :frames, [frame("in:wifi_sites")])
    instance = MobilePackageContract.instance(nil)

    view = %{
      "version" => 1,
      "panels" => panels,
      "variables" => Keyword.get(opts, :variables, %{}),
      "default_time_range" => opts[:time]
    }

    manifest = Map.merge(MobilePackageContract.manifest(), %{"data_frames" => frames, "mobile_view" => view})
    manifest = if schema = opts[:schema], do: Map.put(manifest, "settings_schema", schema), else: manifest
    package = %{instance.dashboard_package | manifest: manifest, data_frames: frames}

    MobilePackage.build(%{
      instance
      | id: "00000000-0000-4000-8000-0000000000b1",
        settings: Keyword.get(opts, :settings, %{}),
        dashboard_package: package
    })
  end

  # As the apps get it, after a check against the documented schema.
  defp basemap(settings) do
    definition = [map([@layer])] |> open([]) |> MobileDashboardJSON.package_definition([], MapSet.new(), settings)
    document = definition |> Jason.encode!() |> Jason.decode!()
    assert {:ok, _} = OpenApiSpex.cast_value(document, MobileSpec.schemas()["MobilePackageDashboard"])
    document["basemap"]
  end

  defp map(layers), do: %{"title" => "Map", "visual_type" => "map", "layers" => layers}
  defp frame(query, id \\ "sites"), do: %{"id" => id, "query" => query, "limit" => 100}

  defp layer_query(opened, variables, time, layer \\ "sites") do
    {:ok, layer} = opened.panels |> hd() |> MobilePackage.layer(layer)
    assert {:ok, %{arrow: _}} = MobilePackage.layer_data(scope(Ecto.UUID.generate()), opened, layer, variables, time)
    assert [query] = ran()
    query
  end

  defp data(opened, %{panel: panel} = entry) do
    result = MobilePackage.panel_result(scope(), opened, entry, %{}, nil)
    assert %{error: nil, data: data} = MobilePanelJSON.panel(panel, result, nil, ~U[2026-06-12 12:00:00Z])
    data
  end

  defp ran do
    receive do
      {:ran, query} -> [query | ran()]
    after
      0 -> []
    end
  end

  defp scope(id \\ "00000000-0000-4000-8000-000000000001", permissions \\ ["analytics.view"]) do
    Scope.for_user(%User{id: id, role: :viewer, status: :active}, permissions: MapSet.new(permissions))
  end
end

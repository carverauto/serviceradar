defmodule ServiceRadarWebNGWeb.Api.MobileSpecTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias ServiceRadarWebNGWeb.Api.OpenApiV2Controller
  alias ServiceRadarWebNGWeb.MobileContract
  alias ServiceRadarWebNGWeb.OpenAPI.MobileSpec

  @moduletag :db_free

  test "the live document describes the mobile endpoints at their real paths" do
    conn = :get |> conn("/api/v2/open_api") |> OpenApiV2Controller.show(%{})
    paths = Jason.decode!(conn.resp_body)["paths"]

    # Discovery is the one that needs no sign-in.
    assert paths["/.well-known/serviceradar/mobile"]["get"]["security"] == []
    assert paths["/api/mobile/v1/bootstrap"]["get"]["operationId"] == "getMobileBootstrap"
  end

  test "every route of the apps is documented, and nothing else is" do
    routes =
      for %{path: "/api/mobile/v1" <> _ = path, verb: verb} <- Phoenix.Router.routes(ServiceRadarWebNGWeb.Router) do
        {verb, Regex.replace(~r/:(\w+)/, path, "{\\1}")}
      end

    documented =
      for {"/api/mobile/v1" <> _ = path, item} <- MobileSpec.paths(), verb <- [:get, :post], Map.get(item, verb) do
        {verb, path}
      end

    assert Enum.sort(documented) == Enum.sort(routes)
  end

  test "the documented schemas match what the server sends" do
    for {name, schema} <- [
          {"discovery.json", "MobileDiscovery"},
          {"discovery_unavailable.json", "MobileDiscovery"},
          {"bootstrap.json", "MobileBootstrap"},
          {"bootstrap_no_home_dashboard.json", "MobileBootstrap"},
          {"dashboards_root.json", "MobileDashboardLevel"},
          {"dashboards_folder.json", "MobileDashboardLevel"},
          {"dashboards_search.json", "MobileDashboardSearch"},
          {"dashboard.json", "MobileDashboard"},
          {"dashboard_package.json", "MobilePackageDashboard"},
          {"panel_map.json", "MobileDashboardPanel"},
          {"panel_value.json", "MobileDashboardPanel"},
          {"panel_gauge.json", "MobileDashboardPanel"},
          {"panel_availability.json", "MobileDashboardPanel"},
          {"panel_series.json", "MobileDashboardPanel"},
          {"panel_categories.json", "MobileDashboardPanel"},
          {"panel_status_list.json", "MobileDashboardPanel"},
          {"panel_table.json", "MobileDashboardPanel"},
          {"panel_pivot.json", "MobileDashboardPanel"},
          {"panel_error.json", "MobileDashboardPanel"},
          {"alert_acknowledged.json", "MobileAlertChange"},
          {"alert_already_acknowledged.json", "MobileAlertChange"},
          {"alert_snoozed.json", "MobileAlertChange"},
          {"camera_playback.json", "MobileCameraPlayback"}
        ] do
      document = name |> MobileContract.document() |> Jason.encode!() |> Jason.decode!()
      schema = Map.fetch!(MobileSpec.schemas(), schema)

      assert {:ok, _} = OpenApiSpex.cast_value(document, schema)
      assert undocumented(document, schema) == [], "#{name} has fields the document omits"
    end
  end

  # A cast rejects missing and mistyped fields but accepts extra ones.
  defp undocumented(%{} = value, %{type: :object, properties: %{} = properties}) do
    documented = Map.new(properties, fn {name, schema} -> {Atom.to_string(name), schema} end)

    Enum.flat_map(value, fn {name, field} ->
      case documented do
        %{^name => schema} -> undocumented(field, schema)
        _ -> [name]
      end
    end)
  end

  defp undocumented(%{"kind" => kind} = value, %{oneOf: [_ | _] = schemas}) do
    undocumented(value, Enum.find(schemas, &(&1.properties.kind.enum == [kind])))
  end

  defp undocumented(values, %{type: :array, items: schema}) when is_list(values),
    do: Enum.flat_map(values, &undocumented(&1, schema))

  defp undocumented(_value, _schema), do: []
end

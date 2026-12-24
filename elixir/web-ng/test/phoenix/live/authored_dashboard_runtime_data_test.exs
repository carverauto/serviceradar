defmodule ServiceRadarWebNGWeb.AuthoredDashboardRuntimeDataTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData

  @moduletag :db_free

  defmodule SRQLStub do
    @moduledoc false
    def query(_query, %{scope: :denied}), do: {:error, :forbidden}
    def query(_query, _opts), do: {:ok, %{"results" => []}}
  end

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, SRQLStub)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)
  end

  test "a time range replaces the query's own, and not text that came from a variable" do
    variables = DashboardVariables.list(%{variables: %{"name" => %{"default" => "x"}}})
    panel = %{srql_query: "in:logs time:last_7d message:${name}", visual_type: :table}
    values = %{"name" => "at time:last_30d"}

    assert {:ok, %{query: query}} = RuntimeData.preview_panel_query(:user, panel, values, variables, time: "last_1h")
    assert query == ~s(in:logs message:"at time:last_30d" time:last_1h limit:250)

    assert {:ok, %{query: query}} = RuntimeData.preview_panel_query(:user, panel, values, variables)
    assert query == ~s(in:logs time:last_7d message:"at time:last_30d" limit:250)
  end

  test "the query runs with the caller's scope" do
    panel = %{srql_query: "in:logs", visual_type: :table}
    assert {:error, :forbidden} = RuntimeData.preview_panel_query(:denied, panel, %{}, [], time: "last_1h")
  end

  test "a camera grid keeps having no default time range" do
    camera_grid = %{srql_query: "in:cameras", visual_type: :camera_grid}
    assert {:ok, %{query: "in:cameras limit:250"}} = RuntimeData.preview_panel_query(:user, camera_grid, %{}, [])

    assert {:ok, %{query: "in:cameras time:last_6h limit:250"}} =
             RuntimeData.preview_panel_query(:user, camera_grid, %{}, [], time: "last_6h")
  end
end

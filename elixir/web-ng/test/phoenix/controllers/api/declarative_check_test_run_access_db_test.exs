defmodule ServiceRadarWebNGWeb.Api.DeclarativeCheckTestRunAccessDbTest do
  @moduledoc """
  What a declarative-check test run may read, on the inline route and on the
  route of a saved check: the entities its caller may view through the SRQL API.
  """
  use ServiceRadarWebNGWeb.ConnCase, async: true
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.DeclarativeChecks
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.DeclarativeCheckController, as: Controller

  @moduletag :web_ng_shared_fixture_db

  @evaluate "declarative_checks.evaluate"

  setup do
    device = device_fixture(%{uid: "sr:test-run-access-#{System.unique_integer([:positive])}"})
    %{devices_query: ~s|in:devices uid:"#{device.uid}" stats:"count() as total"|}
  end

  for route <- [:inline, :saved] do
    describe "#{route} test run" do
      @describetag route: route

      test "reads an entity its caller may view", %{conn: conn, route: route, devices_query: query} do
        result = conn |> test_run(route, query, ["devices.view"]) |> json_response(200)

        assert %{"error" => nil, "output" => %{"payload" => %{"rows" => rows}}} = query_trace(result)
        assert rows == [%{"total" => 1}]
      end

      test "is refused for an entity its caller may not view", %{conn: conn, route: route, devices_query: query} do
        refused = conn |> test_run(route, query, ["observability.logs.view"]) |> json_response(403)
        assert refused["error"] == "forbidden"

        refused = conn |> test_run(route, "in:logs limit:1", ["devices.view"]) |> json_response(403)
        assert refused["error"] == "forbidden"
      end

      test "applies the caller's permissions to the query after inputs are filled in", %{conn: conn, route: route} do
        query = ~s|in:{{inputs.entity}} stats:"count() as total"|
        overrides = &%{"parameter_overrides" => %{"entity" => &1}}

        allowed = conn |> test_run(route, query, ["devices.view"], overrides.("devices")) |> json_response(200)
        assert query_trace(allowed)["error"] == nil

        assert conn |> test_run(route, query, ["devices.view"], overrides.("logs")) |> json_response(403)
      end

      test "reads dashboards only for a caller who may view every dashboard", %{conn: conn, route: route} do
        query = "in:dashboards limit:1"

        assert conn |> test_run(route, query, ["analytics.view"]) |> json_response(403)

        assert conn
               |> test_run(route, query, ["analytics.view", "analytics.dashboards.view_all"])
               |> json_response(200)
      end
    end
  end

  defp test_run(conn, route, query, permissions, run_params \\ %{}) do
    scope = %Scope{
      user: %{id: Ecto.UUID.generate(), email: "evaluator@example.com", role: :operator},
      permissions: MapSet.new([@evaluate | permissions])
    }

    conn
    |> assign(:current_scope, scope)
    |> request(route, check_doc(query), run_params)
  end

  defp request(conn, :inline, doc, run_params) do
    call(conn, :test_run_inline, Map.put(run_params, "document", doc), %{})
  end

  defp request(conn, :saved, %{"slug" => slug} = doc, run_params) do
    {:ok, _check} = DeclarativeChecks.create_check(doc, actor: system_actor())
    call(conn, :test_run, run_params, %{"slug" => slug})
  end

  defp call(conn, action, params, path_params) do
    Controller.call(%{conn | params: params, path_params: path_params}, Controller.init(action))
  end

  defp query_trace(%{"data" => %{"node_traces" => traces}}) do
    Enum.find(traces, &(&1["node_id"] == "query"))
  end

  defp check_doc(query) do
    %{
      "schema_version" => 1,
      "slug" => "test-run-access-#{System.unique_integer([:positive])}",
      "name" => "Test run access",
      "state" => "draft",
      "schedule" => %{"interval_seconds" => 300, "timeout_seconds" => 20, "jitter_seconds" => 0},
      "target_binding" => %{"mode" => "singleton"},
      "inputs" => [%{"key" => "entity", "type" => "string", "default" => "devices"}],
      "credential_slots" => [],
      "nodes" => [
        %{"id" => "query", "kind" => "srql_query", "config" => %{"query" => query, "limit" => 5}},
        %{
          "id" => "assert",
          "kind" => "threshold_assert",
          "config" => %{"field" => "row_count", "crit" => %{"op" => "==", "value" => 0}}
        },
        %{"id" => "out", "kind" => "alert_output", "config" => %{}}
      ],
      "edges" => [
        %{"id" => "e1", "source" => "query", "target" => "assert"},
        %{"id" => "e2", "source" => "assert", "target" => "out"}
      ],
      "alert_policy" => %{"open_on_statuses" => ["down"]}
    }
  end
end

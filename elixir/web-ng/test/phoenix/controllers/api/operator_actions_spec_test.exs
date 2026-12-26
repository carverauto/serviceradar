defmodule ServiceRadarWebNGWeb.Api.OperatorActionsSpecTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec
  alias ServiceRadarWebNGWeb.OpenAPI.OperatorActionsSpec
  alias ServiceRadarWebNGWeb.Plugs.RequireConfigurationScope
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  @expected_routes [
    {:post, "/api/v1/devices/{uid}/endpoint-inventory/query"},
    {:post, "/api/v1/endpoint-inventory/cohort-query"},
    {:post, "/api/v1/devices/{uid}/endpoint-inventory/scan"},
    {:get, "/api/v1/northbound-actions"},
    {:post, "/api/v1/northbound-actions/launch"},
    {:post, "/api/v1/diagnostics/mtr"},
    {:post, "/api/v1/diagnostics/mtr/bulk"},
    {:post, "/api/v1/alerts/bulk/acknowledge"},
    {:post, "/api/v1/alerts/bulk/snooze"},
    {:post, "/api/v1/alerts/bulk/unsnooze"},
    {:get, "/api/admin/jobs"},
    {:get, "/api/admin/jobs/{id}"},
    {:post, "/api/admin/jobs/{id}/trigger"},
    {:get, "/api/admin/edge/dead-letters"},
    {:post, "/api/admin/edge/dead-letters/replay"},
    {:post, "/api/admin/edge/dead-letters/purge"},
    {:get, "/api/admin/netperf/policies"},
    {:post, "/api/admin/netperf/policies"},
    {:get, "/api/admin/netperf/policies/{id}"},
    {:patch, "/api/admin/netperf/policies/{id}"},
    {:delete, "/api/admin/netperf/policies/{id}"},
    {:post, "/api/admin/netperf/policies/{id}/enable"},
    {:post, "/api/admin/netperf/policies/{id}/disable"},
    {:get, "/api/admin/netperf/responders"},
    {:post, "/api/admin/netperf/responders"},
    {:get, "/api/admin/netperf/responders/{id}"},
    {:patch, "/api/admin/netperf/responders/{id}"},
    {:delete, "/api/admin/netperf/responders/{id}"},
    {:post, "/api/admin/netperf/responders/{id}/enable"},
    {:post, "/api/admin/netperf/responders/{id}/disable"},
    {:post, "/api/admin/netperf/responders/{id}/bump-authority-epoch"},
    {:get, "/api/admin/netperf/profiles"},
    {:post, "/api/admin/netperf/profiles"},
    {:get, "/api/admin/netperf/profiles/{id}"},
    {:patch, "/api/admin/netperf/profiles/{id}"},
    {:delete, "/api/admin/netperf/profiles/{id}"},
    {:get, "/api/admin/netperf/runs"},
    {:post, "/api/admin/netperf/runs"}
  ]

  test "AdminSpec includes every P0 Batch 1 operator action route and matching router entry" do
    doc = AdminSpec.document()
    paths = doc["paths"]
    spec_paths = OperatorActionsSpec.paths()

    assert spec_paths |> Map.keys() |> Enum.sort() ==
             @expected_routes |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()

    router_routes =
      MapSet.new(
        for %{path: path, verb: verb} <- Phoenix.Router.routes(Router) do
          {verb, Regex.replace(~r/:(\w+)/, path, "{\\1}")}
        end
      )

    for {verb, path} <- @expected_routes do
      verb_str = Atom.to_string(verb)
      assert is_map(get_in(paths, [path, verb_str])), "missing #{verb_str} #{path} in AdminSpec"
      assert MapSet.member?(router_routes, {verb, path}), "missing #{verb_str} #{path} in Router"
    end
  end

  test "RequireConfigurationScope rejects legacy static API keys and read-only scopes on operator actions" do
    static_conn =
      :post
      |> Phoenix.ConnTest.build_conn("/api/admin/jobs/abc/trigger")
      |> Plug.Conn.assign(:current_scope, %Scope{user: nil})
      |> Plug.Conn.assign(:api_key_auth, true)
      |> RequireConfigurationScope.call([])

    assert static_conn.halted
    assert static_conn.status == 401

    read_conn =
      :post
      |> Phoenix.ConnTest.build_conn("/api/v1/alerts/bulk/acknowledge")
      |> Plug.Conn.assign(:current_scope, %Scope{user: %{id: "u1", status: :active}})
      |> Plug.Conn.assign(:api_token_scope, :read)
      |> RequireConfigurationScope.call([])

    assert read_conn.halted
    assert read_conn.status == 403
  end
end

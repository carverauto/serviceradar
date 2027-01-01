defmodule ServiceRadarWebNGWeb.Api.TopologyReplayControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadar.NetworkDiscovery.TopologyReplay
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.TopologyController
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  defmodule FakeTopologyReplayService do
    @moduledoc false

    def list_frames(%{user: %{role: :restricted}}, _params), do: {:error, :forbidden}

    def list_frames(_scope, params) do
      case TopologyReplay.parse_range_params(params) do
        {:ok, range} ->
          {:ok,
           %{
             frames: [
               %{
                 id: Ecto.UUID.generate(),
                 captured_at: DateTime.to_iso8601(range.start_at),
                 snapshot_version: 1,
                 node_count: 1,
                 edge_count: 1,
                 nodes: [
                   %{
                     "uid" => "sr:router-1",
                     "hostname" => "core-sfo1.example.net",
                     "latitude" => 37.7749,
                     "longitude" => -122.4194,
                     "cpu_pct" => 24.5,
                     "memory_pct" => 41.2,
                     "uptime_seconds" => 86_400,
                     "is_available" => true
                   }
                 ],
                 edges: [
                   %{
                     "source_uid" => "sr:router-1",
                     "target_uid" => "sr:router-2",
                     "source_if" => "et-0/0/1",
                     "source_if_uid" => "ifindex:1",
                     "capacity_bps" => 10_000_000_000,
                     "rx_bps" => 4_200_000_000,
                     "tx_bps" => 3_100_000_000,
                     "utilization_pct" => 42.0,
                     "errors_per_sec" => 0.0,
                     "discards_per_sec" => 0.0
                   }
                 ]
               }
             ],
             meta: %{
               start: DateTime.to_iso8601(range.start_at),
               end: DateTime.to_iso8601(range.end_at),
               count: 1,
               limit: range.limit
             }
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :topology_replay_service)
    previous_live = Application.get_env(:serviceradar_web_ng, :topology_replay_live_provider)
    Application.put_env(:serviceradar_web_ng, :topology_replay_service, FakeTopologyReplayService)

    Application.put_env(:serviceradar_web_ng, :topology_replay_live_provider, fn ->
      %{
        captured_at: "2026-12-31T12:00:00Z",
        edge_count: 1,
        edges: [
          %{
            "source_uid" => "sr:router-1",
            "target_uid" => "sr:router-2",
            "source_if" => "et-0/0/1",
            "capacity_bps" => 100_000_000_000,
            "rx_bps" => 25_000_000_000,
            "tx_bps" => 18_000_000_000,
            "utilization_pct" => 25.0,
            "errors_per_sec" => 0.0,
            "discards_per_sec" => 0.0,
            "status" => "up"
          }
        ]
      }
    end)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_web_ng, :topology_replay_service)
      else
        Application.put_env(:serviceradar_web_ng, :topology_replay_service, previous)
      end

      if is_nil(previous_live) do
        Application.delete_env(:serviceradar_web_ng, :topology_replay_live_provider)
      else
        Application.put_env(:serviceradar_web_ng, :topology_replay_live_provider, previous_live)
      end
    end)

    :ok
  end

  test "router binds GET /api/v1/topology/replay on browser+bearer api_auth pipeline" do
    route = Phoenix.Router.route_info(Router, "GET", "/api/v1/topology/replay", "localhost")
    assert %{plug: TopologyController, plug_opts: :replay, pipe_through: pipes} = route
    assert :api_auth in pipes
  end

  test "returns ordered timestamped replay frames alongside live topology edges" do
    conn =
      :viewer
      |> scoped_conn()
      |> TopologyController.replay(%{
        "start" => "2026-12-30T00:00:00Z",
        "end" => "2026-12-31T00:00:00Z",
        "limit" => "50"
      })

    assert %{
             "data" => %{
               "live" => %{
                 "edge_count" => 1,
                 "edges" => [%{"source_uid" => "sr:router-1", "utilization_pct" => 25.0}]
               },
               "frames" => [
                 %{
                   "node_count" => 1,
                   "edge_count" => 1,
                   "edges" => [%{"utilization_pct" => 42.0, "source_if_uid" => "ifindex:1"}]
                 }
               ],
               "meta" => %{"count" => 1, "limit" => 50}
             }
           } = json_response(conn, 200)
  end

  test "rejects invalid time window with 400" do
    conn =
      :viewer
      |> scoped_conn()
      |> TopologyController.replay(%{
        "start" => "2026-12-31T00:00:00Z",
        "end" => "2026-12-30T00:00:00Z"
      })

    assert %{"error" => "invalid_request"} = json_response(conn, 400)
  end

  test "rejects unauthenticated and forbidden callers" do
    conn_401 = TopologyController.replay(build_conn(), %{})
    assert %{"error" => "unauthorized"} = json_response(conn_401, 401)

    conn_403 =
      :restricted
      |> scoped_conn()
      |> TopologyController.replay(%{})

    assert %{"error" => "forbidden"} = json_response(conn_403, 403)
  end

  defp scoped_conn(role) do
    scope = Scope.for_user(%{id: Ecto.UUID.generate(), role: role, email: "#{role}@example.net"})
    assign(build_conn(), :current_scope, scope)
  end
end

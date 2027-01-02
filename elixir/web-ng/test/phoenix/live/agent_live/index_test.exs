defmodule ServiceRadarWebNGWeb.AgentLive.IndexTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.AccountsFixtures

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    user = AccountsFixtures.user_fixture(%{role: :admin})
    conn = log_in_user(conn, user)

    old = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.RecordingSRQLStub)

    :persistent_term.put({__MODULE__, :test_pid}, self())

    on_exit(fn ->
      :persistent_term.erase({__MODULE__, :test_pid})

      if is_nil(old) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, old)
      end
    end)

    %{conn: conn}
  end

  test "renders release distribution and filters on the agents index", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/agents")

    assert html =~ "Reported version distribution"
    assert has_element?(view, "th", "Reported version")
    assert html =~ "Rollout States"
    assert html =~ "Target Version"
    assert html =~ "1.2.3"
    assert html =~ "Healthy"
    assert html =~ "Failed"
    assert html =~ "Select Visible"
    assert html =~ "Roll Out Visible Cohort"
    assert html =~ "cohort=custom"
    assert html =~ "agent_ids=agent-1%0Aagent-2"
  end

  test "builds a selected-agent rollout handoff from explicit inventory selection", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/agents")

    lv
    |> element("#select-agent-agent-2")
    |> render_click()

    html = render(lv)

    assert html =~ "Roll Out Selected"
    assert html =~ "agent_ids=agent-2"
    assert html =~ "source=agents_selection"
  end

  test "capability cells summarize unavailable markers without rendering a badge wall", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/agents")

    assert html =~ "2 active"
    assert html =~ "1 unavailable"
    assert html =~ "Reported details"
    assert html =~ "host-network-visibility.flow_attribution.unavailable"
  end

  test "applies rollout filters through the agents index controls", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/agents")

    lv
    |> form("#agent-release-filters-form", %{
      "filters" => %{
        "release_rollout_state" => "failed",
        "desired_version" => "2.0.0"
      }
    })
    |> render_submit()

    queries = collect_srql_queries([])

    assert Enum.any?(queries, fn query ->
             String.contains?(query, "release_rollout_state:failed") and
               String.contains?(query, "desired_version:2.0.0")
           end)
  end

  test "toggles retired and superseded agents via include_deleted:true", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/agents")

    assert has_element?(lv, "#toggle-show-retired-agents")
    refute html =~ "Retired"
    refute html =~ "Superseded"

    html =
      lv
      |> element("#toggle-show-retired-agents")
      |> render_click()

    queries = collect_srql_queries([])
    assert Enum.any?(queries, &String.contains?(&1, "include_deleted:true"))
    assert html =~ "Retired"
    assert html =~ "Superseded"
    assert html =~ "Showing retired / superseded"

    lv
    |> element("#toggle-show-retired-agents")
    |> render_click()

    after_queries = collect_srql_queries([])
    refute List.last(after_queries) =~ "include_deleted:true"
  end

  test "normalizes duplicate live registry rows by logical agent id" do
    stale_connected_at = ~U[2026-05-15 22:49:58Z]
    fresh_connected_at = ~U[2026-05-15 22:51:56Z]

    agents =
      ServiceRadarWebNGWeb.AgentLive.Index.normalize_live_agents([
        %{
          key: {:agent, "agent-host03", :old_gateway},
          agent_id: "agent-host03",
          status: :connected,
          partition_id: "default",
          connected_at: stale_connected_at,
          last_heartbeat: ~U[2026-05-15 22:51:36Z],
          capabilities: [:icmp]
        },
        %{
          key: {:agent, "agent-host03", :new_gateway},
          agent_id: "agent-host03",
          status: :connected,
          partition_id: "default",
          connected_at: fresh_connected_at,
          last_heartbeat: ~U[2026-05-15 23:00:57Z],
          capabilities: [:icmp, :sweep]
        },
        %{
          key: {:agent, "k8s-agent", :gateway},
          status: :connected,
          partition_id: "default",
          connected_at: ~U[2026-05-15 22:49:35Z],
          last_heartbeat: ~U[2026-05-15 22:59:07Z],
          capabilities: [:icmp]
        }
      ])

    assert Enum.map(agents, & &1.agent_id) == ["agent-host03", "k8s-agent"]

    assert %{
             connected_at: ^fresh_connected_at,
             capabilities: [:icmp, :sweep]
           } = Enum.find(agents, &(&1.agent_id == "agent-host03"))
  end

  defp collect_srql_queries(acc) do
    receive do
      {:srql_query, query} when is_binary(query) ->
        collect_srql_queries([query | acc])
    after
      100 ->
        Enum.reverse(acc)
    end
  end

  defmodule RecordingSRQLStub do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    def query(query) when is_binary(query), do: query(query, %{})

    @impl true
    def query(query, _opts) when is_binary(query) do
      case :persistent_term.get({ServiceRadarWebNGWeb.AgentLive.IndexTest, :test_pid}, nil) do
        pid when is_pid(pid) -> send(pid, {:srql_query, query})
        _ -> :ok
      end

      results =
        if String.contains?(query, "include_deleted:true") do
          sample_agents() ++ retired_agents()
        else
          sample_agents()
        end

      {:ok,
       %{
         "results" => results,
         "pagination" => %{},
         "error" => nil
       }}
    end

    @impl true
    def query_request(%{"query" => query}) when is_binary(query), do: query(query, %{})
    def query_request(_payload), do: {:error, :invalid_request}

    defp sample_agents do
      [
        %{
          "uid" => "agent-1",
          "name" => "Alpha",
          "gateway_id" => "gw-1",
          "version" => "1.2.3",
          "desired_version" => "1.2.3",
          "release_rollout_state" => "healthy",
          "last_update_at" => "2026-03-27T18:00:00Z",
          "last_seen_time" => "2026-03-27T18:01:00Z",
          "capabilities" => [
            "agent",
            "host-network-visibility",
            "host-network-visibility.flow_attribution.unavailable"
          ]
        },
        %{
          "uid" => "agent-2",
          "name" => "Beta",
          "gateway_id" => "gw-2",
          "version" => "1.1.0",
          "desired_version" => "2.0.0",
          "release_rollout_state" => "failed",
          "last_update_error" => "digest mismatch",
          "last_update_at" => "2026-03-27T18:02:00Z",
          "last_seen_time" => "2026-03-27T18:03:00Z",
          "capabilities" => ["agent"]
        }
      ]
    end

    defp retired_agents do
      [
        %{
          "uid" => "agent-retired-1",
          "name" => "OldHost",
          "gateway_id" => nil,
          "status" => "superseded",
          "superseded_at" => "2026-03-26T12:00:00Z",
          "superseded_by" => nil,
          "last_seen_time" => "2026-03-25T12:00:00Z",
          "capabilities" => ["agent"]
        },
        %{
          "uid" => "agent-superseded-1",
          "name" => "ReplacedHost",
          "gateway_id" => nil,
          "status" => "superseded",
          "superseded_at" => "2026-03-26T13:00:00Z",
          "superseded_by" => "agent-1",
          "last_seen_time" => "2026-03-25T13:00:00Z",
          "capabilities" => ["agent"]
        }
      ]
    end
  end
end

defmodule ServiceRadarWebNGWeb.DiagnosticsLive.MtrRunPermissionTest do
  @moduledoc """
  Who may start an MTR trace, and whom the queued command names.

  The events are sent to the page directly, so the answer comes from the event
  handler and not from a control the page leaves out.
  """
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Observability.MtrAutomationDispatcher
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Repo

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @denied "You do not have permission to run MTR traces"

  setup do
    %{agent_id: "agent-mtr-permission-#{System.unique_integer([:positive])}"}
  end

  describe "the MTR diagnostics page" do
    test "queues nothing for a user who may not run scans", %{conn: conn, agent_id: agent_id} do
      conn = log_in_user(conn, AshTestHelpers.viewer_user_fixture())
      {:ok, view, _html} = live(conn, ~p"/diagnostics/mtr")
      render_async(view)

      refute has_element?(view, "button[phx-click='open_mtr_modal']")
      refute has_element?(view, "button[phx-click='open_bulk_mtr_modal']")

      for {event, params} <- run_events(agent_id) do
        assert render_hook(view, event, params) =~ @denied, event
        render_hook(view, "lv:clear-flash", %{})
      end

      assert commands(agent_id) == []
    end

    test "records the operator who asked on every queued command", %{conn: conn, agent_id: agent_id} do
      operator = AshTestHelpers.operator_user_fixture()
      {:ok, view, _html} = conn |> log_in_user(operator) |> live(~p"/diagnostics/mtr")
      render_async(view)

      assert has_element?(view, "button[phx-click='open_mtr_modal']")
      assert has_element?(view, "button[phx-click='open_bulk_mtr_modal']")

      for {event, params} <- run_events(agent_id) do
        already_queued = MapSet.new(commands(agent_id), & &1.id)
        refute render_hook(view, event, params) =~ @denied, event

        assert [command] = Enum.reject(commands(agent_id), &(&1.id in already_queued))
        assert command.requested_by == to_string(operator.id), event
      end
    end

    test "a bulk target query reads only what the operator may read", %{conn: conn, agent_id: agent_id} do
      conn = log_in_user(conn, AshTestHelpers.operator_user_fixture())
      {:ok, view, _html} = live(conn, ~p"/diagnostics/mtr")
      render_async(view)
      view |> element("button[phx-click='open_bulk_mtr_modal']") |> render_click()

      denied = "You do not have permission to query these SRQL targets"

      # Operators do not hold the cases permission; a query that names no entity reads devices.
      for {query, denied?} <- [{"in:cases", true}, {"hostname:#{agent_id}", false}, {"192.0.2.10 in:cases", true}] do
        params = %{"bulk_mtr" => %{"agent_id" => agent_id, "target_query" => query}}

        assert render_hook(view, "run_bulk_mtr", params) =~ denied == denied?, query
      end

      assert commands(agent_id) == []
    end
  end

  test "Queue MTR on the device page needs the permission to run scans", %{conn: conn} do
    device_uid = "sr:mtr-permission-#{System.unique_integer([:positive])}"

    Repo.insert_all("ocsf_devices", [
      %{
        uid: device_uid,
        type_id: 0,
        hostname: "host01.example.com",
        ip: "192.0.2.10",
        is_available: true,
        first_seen_time: ~U[2100-01-01 00:00:00Z],
        last_seen_time: ~U[2100-01-01 00:00:00Z]
      }
    ])

    {:ok, view, _html} =
      conn |> log_in_user(AshTestHelpers.viewer_user_fixture()) |> live(~p"/devices/#{device_uid}")

    assert render_hook(view, "run_mtr", %{}) =~ @denied

    {:ok, view, _html} =
      conn |> log_in_user(AshTestHelpers.operator_user_fixture()) |> live(~p"/devices/#{device_uid}")

    refute render_hook(view, "run_mtr", %{}) =~ @denied
  end

  test "a trace a policy places for a user names that user", %{agent_id: agent_id} do
    operator = AshTestHelpers.operator_user_fixture()

    session = %{
      key: {:agent_control, "default", agent_id, :gateway@host01},
      metadata: %{"agent_id" => agent_id, "partition_id" => "default", "capabilities" => ["mtr"]}
    }

    target = %{
      target: "192.0.2.10",
      target_ip: "192.0.2.10",
      partition_id: "default",
      target_key: "device:sr:#{agent_id}"
    }

    # The listed agent has no live control session, so the command is recorded and not delivered.
    assert {:error, :dispatch_failed} =
             MtrAutomationDispatcher.dispatch_for_mode(
               target,
               %{target_selector: %{}, baseline_canary_vantages: 0},
               :baseline,
               nil,
               session_lister: fn -> [session] end,
               actor: operator
             )

    assert [command] = commands(agent_id)
    assert command.requested_by == to_string(operator.id)
  end

  defp run_events(agent_id) do
    trace = %{"target" => "192.0.2.10", "agent_id" => agent_id, "protocol" => "icmp"}

    [
      {"run_mtr", %{"mtr" => trace}},
      {"run_again", trace},
      {"run_bulk_mtr", %{"bulk_mtr" => %{"targets" => "192.0.2.10", "agent_id" => agent_id, "protocol" => "icmp"}}}
    ]
  end

  defp commands(agent_id) do
    AgentCommand
    |> Ash.Query.filter(agent_id == ^agent_id)
    |> Ash.read!(actor: AshTestHelpers.system_actor())
  end
end

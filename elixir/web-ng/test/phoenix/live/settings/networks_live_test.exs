defmodule ServiceRadarWebNGWeb.Settings.NetworksLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias Ash.Error.Invalid
  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepProfile
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AccountsFixtures

  @moduletag :web_ng_shared_fixture_db
  setup do
    ensure_mikrotik_table!()
    :ok
  end

  setup :register_and_log_in_admin_user

  test "lists sweep groups on the groups tab", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Group #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, _lv, html} = live(conn, ~p"/settings/networks")

    assert html =~ "Sweep Groups"
    assert html =~ group.name
  end

  test "renders independent run-now member progress and immediate dispatch failures", %{
    conn: conn,
    scope: scope
  } do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Fanout Group #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, live_view, _html} = live(conn, ~p"/settings/networks")

    send(live_view.pid, {
      :sweep_dispatch,
      %{
        sweep_group_id: group.id,
        sweep_dispatch_id: "dispatch-old",
        sweep_dispatch_generation: "1",
        phase: :finished,
        commands: [%{agent_id: "agent-old", command_id: "command-old"}],
        failures: []
      }
    })

    send(live_view.pid, {
      :command_result,
      %{
        sweep_group_id: group.id,
        sweep_dispatch_id: "dispatch-new",
        sweep_dispatch_generation: "2",
        command_id: "command-a",
        agent_id: "agent-a",
        message: "completed A",
        success: true,
        payload: %{hosts: 8}
      }
    })

    assert render(element(live_view, "#sweep-command-member-command-old")) =~ "Queued"

    send(live_view.pid, {
      :sweep_dispatch,
      %{
        sweep_group_id: group.id,
        sweep_dispatch_id: "dispatch-new",
        sweep_dispatch_generation: "2",
        phase: :finished,
        commands: [
          %{agent_id: "agent-a", command_id: "command-a"},
          %{agent_id: "agent-b", command_id: "command-b"}
        ],
        failures: [
          %{agent_id: "agent-c", reason: {:agent_capability_missing, "agent-c", "sweep"}}
        ]
      }
    })

    status = render(element(live_view, "#sweep-command-status-#{group.id}"))
    assert status =~ "1 pending, 1 completed, 1 failed"
    assert status =~ "agent-c"
    assert status =~ "Missing sweep capability"
    assert render(element(live_view, "#sweep-command-member-command-a")) =~ "Completed"

    send(live_view.pid, {
      :command_progress,
      %{
        sweep_group_id: group.id,
        sweep_dispatch_id: "dispatch-new",
        sweep_dispatch_generation: "2",
        command_id: "command-b",
        agent_id: "agent-b",
        message: "running B",
        progress_percent: 55
      }
    })

    assert render(element(live_view, "#sweep-command-member-command-b")) =~ "Running 55%"

    send(live_view.pid, {
      :command_ack,
      %{
        sweep_group_id: group.id,
        sweep_dispatch_id: "dispatch-new",
        sweep_dispatch_generation: "2",
        command_id: "command-a",
        agent_id: "agent-a",
        message: "late A ack"
      }
    })

    assert render(element(live_view, "#sweep-command-member-command-a")) =~ "Completed"
    assert render(element(live_view, "#sweep-command-member-command-b")) =~ "Running 55%"

    status = render(element(live_view, "#sweep-command-status-#{group.id}"))
    assert status =~ "1 pending, 1 completed, 1 failed"
  end

  test "shows last run and status from latest execution", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Ran Group #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, execution} =
      SweepGroupExecution
      |> Ash.Changeset.for_create(:start, %{
        sweep_group_id: group.id,
        agent_id: "farm01"
      })
      |> Ash.create(scope: scope)

    {:ok, execution} =
      execution
      |> Ash.Changeset.for_update(:complete, %{hosts_total: 99, hosts_available: 42})
      |> Ash.update(scope: scope)

    {:ok, lv, html} = live(conn, ~p"/settings/networks")

    assert html =~ group.name
    assert html =~ "Completed"

    last_run_at = execution.completed_at || execution.started_at

    assert has_element?(
             lv,
             ~s(time#settings-sweep-group-#{group.id}-last-run-at[datetime="#{DateTime.to_iso8601(last_run_at)}"][data-user-time-zone="Etc/UTC"])
           )
  end

  # Regression for #4076: a sweep group that has run could not be deleted at all.
  # Its executions -- and their host results one level further down -- held
  # foreign keys with no ON DELETE action, so PostgreSQL refused the delete and
  # the operator saw only a generic failure. Any group old enough to be worth
  # deleting is in exactly this shape, which is why the bug looked like "delete
  # is broken" rather than "delete is broken for groups with history".
  test "deletes a sweep group that has execution history", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Deletable Group #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, execution} =
      SweepGroupExecution
      |> Ash.Changeset.for_create(:start, %{
        sweep_group_id: group.id,
        agent_id: "agent-#{unique}"
      })
      |> Ash.create(scope: scope)

    {:ok, host_result} =
      SweepHostResult
      |> Ash.Changeset.for_create(:create, %{
        execution_id: execution.id,
        ip: "192.0.2.10",
        status: :available
      })
      |> Ash.create(scope: scope)

    {:ok, lv, html} = live(conn, ~p"/settings/networks")
    assert html =~ group.name

    # The operator agrees to discarding the history with its size in front of
    # them, not after the fact.
    assert html =~ "1 execution and"

    lv
    |> element(~s(button[phx-click="delete_group"][phx-value-id="#{group.id}"]))
    |> render_click()

    assert render(lv) =~ "Sweep group deleted"
    refute render(lv) =~ group.name

    assert {:error, %Invalid{}} = Ash.get(SweepGroup, group.id, scope: scope)

    # The dependent rows go with the group rather than being left orphaned.
    assert {:error, %Invalid{}} =
             Ash.get(SweepGroupExecution, execution.id, scope: scope)

    assert {:error, %Invalid{}} =
             Ash.get(SweepHostResult, host_result.id, scope: scope)
  end

  for notification <- [
        :refresh_active_scans,
        :sweep_execution_started,
        :sweep_execution_completed,
        :sweep_execution_failed
      ] do
    test "refreshes deletion history on #{notification}", %{conn: conn, scope: scope} do
      unique = System.unique_integer([:positive])

      {:ok, group} =
        SweepGroup
        |> Ash.Changeset.for_create(:create, %{name: "History Group #{unique}", enabled: false})
        |> Ash.create(scope: scope)

      {:ok, lv, _html} = live(conn, ~p"/settings/networks")
      selector = ~s(button[phx-click="delete_group"][phx-value-id="#{group.id}"])
      assert lv |> element(selector) |> render() =~ "no recorded executions"

      {:ok, execution} =
        SweepGroupExecution
        |> Ash.Changeset.for_create(:start, %{
          sweep_group_id: group.id,
          agent_id: "agent-#{unique}"
        })
        |> Ash.create(scope: scope)

      notification = unquote(notification)

      message =
        if notification == :refresh_active_scans do
          notification
        else
          {notification, %{execution_id: execution.id, started_at: execution.started_at}}
        end

      send(lv.pid, message)
      assert lv |> element(selector) |> render() =~ "1 execution and"
    end
  end

  describe "cancelling a running scan" do
    setup do
      previous = Application.fetch_env(:serviceradar_web_ng, :sweep_execution_canceller)

      on_exit(fn ->
        case previous do
          {:ok, canceller} -> Application.put_env(:serviceradar_web_ng, :sweep_execution_canceller, canceller)
          :error -> Application.delete_env(:serviceradar_web_ng, :sweep_execution_canceller)
        end
      end)
    end

    test "an operator closes the run before its agent is asked to stop", %{conn: conn, scope: scope} do
      operator = AccountsFixtures.user_fixture(%{role: :operator})
      {group, execution} = running_sweep_execution!(scope, "operator")
      test_pid = self()

      put_canceller(fn requested, opts ->
        send(test_pid, {:stop_requested, requested, Repo.get!(SweepGroupExecution, requested.id).status, opts})
        {:ok, "command-#{requested.agent_id}"}
      end)

      {:ok, lv, _html} = live(log_in_user(conn, operator), ~p"/settings/networks")
      open_active_scans(lv)

      cancel = "#cancel-sweep-execution-#{execution.id}"
      assert lv |> element(cancel) |> render() =~ "data-confirm"

      lv |> element(cancel) |> render_click()

      # One stop goes to the run's own agent, and only after the run is closed.
      assert_receive {:stop_requested, requested, status_when_stopped, opts}
      refute_received {:stop_requested, _, _, _}
      assert status_when_stopped == :failed
      assert requested.id == execution.id
      assert requested.sweep_group_id == group.id
      assert requested.agent_id == execution.agent_id
      assert opts[:actor].id == operator.id

      closed = Repo.get!(SweepGroupExecution, execution.id)
      assert closed.status == :failed
      assert closed.error_message == "cancelled by #{operator.email}"
      assert %DateTime{} = closed.completed_at
      assert fail_version_actor_ids(execution.id) == [to_string(operator.id)]

      assert render(lv) =~ "Scan cancelled. Its agent was asked to stop."
      refute has_element?(lv, "#running-sweep-execution-#{execution.id}")
    end

    test "the run is still closed when its agent does not support stopping", %{conn: conn, scope: scope} do
      {_group, execution} = running_sweep_execution!(scope, "older-agent")
      test_pid = self()

      put_canceller(fn requested, _opts ->
        send(test_pid, {:stop_requested, requested.id})
        {:error, {:agent_capability_missing, requested.agent_id, "sweep_cancel"}}
      end)

      {:ok, lv, _html} = live(conn, ~p"/settings/networks")
      open_active_scans(lv)
      lv |> element("#cancel-sweep-execution-#{execution.id}") |> render_click()

      execution_id = execution.id
      assert_receive {:stop_requested, ^execution_id}
      assert Repo.get!(SweepGroupExecution, execution.id).status == :failed

      assert render(lv) =~
               "Scan cancelled, but agent #{execution.agent_id} was not stopped. It does not support cancelling scans."
    end

    test "the run is still closed when no agent session is connected", %{conn: conn, scope: scope} do
      # No override: the real command bus finds no control session in this VM.
      Application.delete_env(:serviceradar_web_ng, :sweep_execution_canceller)
      {_group, execution} = running_sweep_execution!(scope, "offline-agent")

      {:ok, lv, _html} = live(conn, ~p"/settings/networks")
      open_active_scans(lv)
      lv |> element("#cancel-sweep-execution-#{execution.id}") |> render_click()

      assert Repo.get!(SweepGroupExecution, execution.id).status == :failed
      assert render(lv) =~ "Scan cancelled, but agent #{execution.agent_id} was not stopped. It is offline."
      assert agent_command_count(execution.agent_id) == 0
    end

    # The operator case holds the role the execution policy accepts, so only the
    # page's own permission check stands between it and the cancel.
    for role <- [:viewer, :operator] do
      test "#{role} role without networks.sweeps.run sees no Cancel and is refused", %{
        conn: conn,
        scope: scope
      } do
        user =
          %{role: unquote(role)}
          |> AccountsFixtures.user_fixture()
          |> grant_permissions(["settings.networks.manage", "networks.sweeps.view"])

        {_group, execution} = running_sweep_execution!(scope, "restricted")
        test_pid = self()

        put_canceller(fn requested, _opts ->
          send(test_pid, {:stop_requested, requested.id})
          {:ok, "command-#{requested.agent_id}"}
        end)

        {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/settings/networks")
        open_active_scans(lv)

        assert has_element?(lv, "#running-sweep-execution-#{execution.id}")
        refute has_element?(lv, "#cancel-sweep-execution-#{execution.id}")

        # A hand-crafted event is refused by the handler, not only hidden.
        render_click(lv, "cancel_sweep_execution", %{"id" => execution.id})

        assert render(lv) =~ "You are not authorized to cancel scans"
        assert Repo.get!(SweepGroupExecution, execution.id).status == :running
        refute_received {:stop_requested, _}
      end
    end

    test "a run that finishes before the click keeps its completed state", %{conn: conn, scope: scope} do
      {_group, execution} = running_sweep_execution!(scope, "finished")
      test_pid = self()

      put_canceller(fn requested, _opts ->
        send(test_pid, {:stop_requested, requested.id})
        {:ok, "command-#{requested.agent_id}"}
      end)

      {:ok, lv, _html} = live(conn, ~p"/settings/networks")
      open_active_scans(lv)
      cancel = "#cancel-sweep-execution-#{execution.id}"
      assert has_element?(lv, cancel)

      # The agent's last chunk lands while the operator is looking at the card.
      {:ok, _completed} =
        execution
        |> Ash.Changeset.for_update(:complete, %{hosts_total: 4, hosts_available: 3})
        |> Ash.update(scope: scope)

      lv |> element(cancel) |> render_click()

      assert render(lv) =~ "That scan is no longer running"
      reloaded = Repo.get!(SweepGroupExecution, execution.id)
      assert reloaded.status == :completed
      assert reloaded.error_message == nil
      refute_received {:stop_requested, _}
    end
  end

  test "switches to profiles tab and lists profiles", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, profile} =
      SweepProfile
      |> Ash.Changeset.for_create(:create, %{name: "Profile #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, lv, _html} = live(conn, ~p"/settings/networks")

    html =
      lv
      |> element("button[phx-value-tab='profiles']")
      |> render_click()

    assert html =~ "Scanner Profiles"
    assert html =~ profile.name
  end

  test "renders new sweep group form with SRQL targeting", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/settings/networks/groups/new")

    assert html =~ "New Sweep Group"
    assert html =~ "Target Query (SRQL)"

    html =
      lv
      |> element("button[aria-label='Toggle query builder']")
      |> render_click()

    assert html =~ "Query Builder"
  end

  test "the new-host discovery setting defaults to on and saves off", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])
    default_name = "Discovery default #{unique}"
    off_name = "Discovery off #{unique}"

    {:ok, view, html} = live(conn, ~p"/settings/networks/groups/new")
    assert html =~ "Add newly found hosts to inventory"

    # The form's own checkbox value is submitted, so this saves whatever it renders.
    view
    |> form("#sweep-group-form", %{
      "form" => %{"name" => default_name, "static_targets" => "198.51.100.0/24"}
    })
    |> render_submit()

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/new")

    view
    |> form("#sweep-group-form", %{
      "form" => %{
        "name" => off_name,
        "static_targets" => "198.51.100.0/24",
        "discover_new_devices" => "false"
      }
    })
    |> render_submit()

    groups = SweepGroup |> Ash.read!(scope: scope) |> Map.new(&{&1.name, &1})

    assert groups[default_name].discover_new_devices
    refute groups[off_name].discover_new_devices
    assert groups[off_name].static_targets == ["198.51.100.0/24"]
  end

  test "sweep group routes never load or retain an eager agent fleet", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Bounded agents #{unique}"})
      |> Ash.create(scope: scope)

    for path <- [
          ~p"/settings/networks",
          ~p"/settings/networks/groups/new",
          ~p"/settings/networks/groups/#{group.id}",
          ~p"/settings/networks/groups/#{group.id}/edit"
        ] do
      queries =
        capture_repo_queries(fn ->
          {:ok, view, _html} = live(conn, path)
          assigns = live_assigns(view)

          refute Map.has_key?(assigns, :agents)
          assert Map.get(assigns, :mapper_agents) == []

          if path == ~p"/settings/networks/groups/new" do
            view
            |> form("#sweep-group-form", %{"form" => %{"name" => "Validation #{unique}"}})
            |> render_change()
          end
        end)

      refute Enum.any?(queries, &agent_query?/1),
             "expected #{path} not to read the agent fleet, got: #{inspect(queries)}"
    end
  end

  test "hydrates builder from edit query with negated list filter", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{
        name: "Builder Hydration #{unique}",
        interval: "1h",
        partition: "default",
        target_query: "in:devices !discovery_sources:(armis)"
      })
      |> Ash.create(scope: scope)

    {:ok, lv, _html} = live(conn, ~p"/settings/networks/groups/#{group.id}/edit")

    lv
    |> element("button[aria-label='Toggle query builder']")
    |> render_click()

    assert has_element?(
             lv,
             "select[name='builder[filters][0][field]'] option[value='discovery_sources'][selected]"
           )

    assert has_element?(
             lv,
             "select[name='builder[filters][0][op]'] option[value='not_equals'][selected]"
           )

    assert has_element?(
             lv,
             "input[name='builder[filters][0][value]'][value='armis']"
           )
  end

  test "agent picker searches, cancels drafts, applies selection, and preserves canonical IDs on validate", %{
    conn: conn
  } do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])

    alpha =
      agent_fixture(gateway, %{
        uid: "picker-alpha-#{unique}",
        name: "Picker Alpha #{unique}",
        capabilities: ["sweep"]
      })

    beta =
      agent_fixture(gateway, %{
        uid: "picker-beta-#{unique}",
        name: "Picker Beta #{unique}",
        capabilities: []
      })

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/new")

    view |> element("#sweep-agent-picker-trigger") |> render_click()
    assert has_element?(view, "#sweep-agent-picker-dialog")

    view
    |> element("#sweep-agent-picker-search")
    |> render_keyup(%{"value" => "  PICKER ALPHA #{unique}  "})

    assert has_element?(view, "[data-agent-picker-uid='#{alpha.uid}']")
    refute has_element?(view, "[data-agent-picker-uid='#{beta.uid}']")

    view
    |> element("input[phx-click='agent_picker_toggle'][phx-value-uid='#{alpha.uid}']")
    |> render_click()

    view
    |> element("#sweep-agent-picker-dialog button[phx-click='agent_picker_cancel']", "Cancel")
    |> render_click()

    refute has_element?(view, "input[name='form[agent_ids][]'][value='#{alpha.uid}']")

    view |> element("#sweep-agent-picker-trigger") |> render_click()

    view
    |> element("input[phx-click='agent_picker_toggle'][phx-value-uid='#{alpha.uid}']")
    |> render_click()

    view |> element("#sweep-agent-picker-selected-tab") |> render_click()
    assert has_element?(view, "[data-agent-picker-uid='#{alpha.uid}']")
    view |> element("button[phx-click='agent_picker_apply']") |> render_click()

    assert has_element?(view, "input[name='form[agent_ids][]'][value='#{alpha.uid}']")

    render_change(view, "validate_group", %{
      "form" => %{
        "name" => "Canonical draft #{unique}",
        "agent_ids" => [beta.uid],
        "agent_assignment_mode" => "selected"
      }
    })

    assert has_element?(view, "input[name='form[agent_ids][]'][value='#{alpha.uid}']")
    refute has_element?(view, "input[name='form[agent_ids][]'][value='#{beta.uid}']")
  end

  test "agent picker rows expose complete visible and accessible agent metadata", %{conn: conn} do
    partition = partition_fixture()
    gateway = gateway_fixture(%{partition_id: partition.id})
    unique = System.unique_integer([:positive])

    agent =
      agent_fixture(gateway, %{
        uid: "metadata-picker-#{unique}",
        name: "Metadata picker #{unique}",
        capabilities: ["sweep"]
      })

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/new")
    view |> element("#sweep-agent-picker-trigger") |> render_click()

    view
    |> element("#sweep-agent-picker-search")
    |> render_keyup(%{"value" => agent.uid})

    assert has_element?(
             view,
             "input[phx-click='agent_picker_toggle'][phx-value-uid='#{agent.uid}']" <>
               "[aria-label='Select #{agent.name}, UID #{agent.uid}, status connecting']"
           )

    browse_row = render(element(view, "[data-agent-picker-uid='#{agent.uid}']"))
    assert browse_row =~ agent.name
    assert browse_row =~ agent.uid
    assert browse_row =~ "Partition #{partition.id}"
    assert browse_row =~ "connecting"
    assert browse_row =~ "sweep"

    view
    |> element("input[phx-click='agent_picker_toggle'][phx-value-uid='#{agent.uid}']")
    |> render_click()

    view |> element("#sweep-agent-picker-selected-tab") |> render_click()
    selected_row = render(element(view, "[data-agent-picker-uid='#{agent.uid}']"))
    assert selected_row =~ agent.name
    assert selected_row =~ agent.uid
    assert selected_row =~ "Partition #{partition.id}"
    assert selected_row =~ "connecting"
    assert selected_row =~ "sweep"
  end

  test "save injects committed IDs, ignores crafted hidden IDs, and rejects selected-empty mode", %{
    conn: conn,
    scope: scope
  } do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])
    selected = agent_fixture(gateway, %{uid: "save-selected-#{unique}", name: "Save selected #{unique}"})
    crafted = agent_fixture(gateway, %{uid: "save-crafted-#{unique}", name: "Save crafted #{unique}"})

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/new")
    view |> element("#sweep-agent-picker-trigger") |> render_click()

    view
    |> element("input[phx-click='agent_picker_toggle'][phx-value-uid='#{selected.uid}']")
    |> render_click()

    view |> element("button[phx-click='agent_picker_apply']") |> render_click()

    name = "Canonical save #{unique}"

    render_submit(view, "save_group", %{
      "form" => %{
        "name" => name,
        "agent_ids" => [crafted.uid],
        "agent_assignment_mode" => "selected"
      }
    })

    group = SweepGroup |> Ash.read!(scope: scope) |> Enum.find(&(&1.name == name))
    assert group.agent_ids == [selected.uid]

    {:ok, empty_view, _html} = live(conn, ~p"/settings/networks/groups/new")

    html =
      render_submit(empty_view, "save_group", %{
        "form" => %{
          "name" => "Rejected empty #{unique}",
          "agent_assignment_mode" => "selected",
          "agent_ids" => [crafted.uid]
        }
      })

    assert html =~ "Select at least one agent"
    refute Enum.any?(Ash.read!(SweepGroup, scope: scope), &(&1.name == "Rejected empty #{unique}"))

    {:ok, all_view, _html} = live(conn, ~p"/settings/networks/groups/new")
    all_name = "Canonical all #{unique}"

    render_submit(all_view, "save_group", %{
      "form" => %{
        "name" => all_name,
        "agent_assignment_mode" => "all",
        "agent_ids" => [crafted.uid]
      }
    })

    all_group = SweepGroup |> Ash.read!(scope: scope) |> Enum.find(&(&1.name == all_name))
    assert all_group.agent_ids == []
  end

  test "many selected agents validate and save without a feature flag", %{conn: conn, scope: scope} do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])

    agents =
      for index <- 1..3 do
        agent_fixture(gateway, %{
          uid: "many-picker-#{unique}-#{index}",
          name: "Many picker #{unique} #{index}"
        })
      end

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/new")
    view |> element("#sweep-agent-picker-trigger") |> render_click()

    view
    |> element("#sweep-agent-picker-search")
    |> render_keyup(%{"value" => "many picker #{unique}"})

    for agent <- agents do
      view
      |> element("input[phx-click='agent_picker_toggle'][phx-value-uid='#{agent.uid}']")
      |> render_click()
    end

    view |> element("button[phx-click='agent_picker_apply']") |> render_click()

    name = "Many selected #{unique}"

    view
    |> form("#sweep-group-form", %{"form" => %{"name" => name}})
    |> render_change()

    view
    |> form("#sweep-group-form", %{"form" => %{"name" => name}})
    |> render_submit()

    group = SweepGroup |> Ash.read!(scope: scope) |> Enum.find(&(&1.name == name))
    assert Enum.sort(group.agent_ids) == Enum.sort(Enum.map(agents, & &1.uid))
  end

  test "closed summary resolves one UID once but keeps multiple UIDs count-only", %{conn: conn} do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])
    first = agent_fixture(gateway, %{uid: "summary-one-#{unique}", name: "Summary One #{unique}"})
    second = agent_fixture(gateway, %{uid: "summary-two-#{unique}", name: "Summary Two #{unique}"})

    singleton_id = insert_sweep_group!("Singleton summary #{unique}", [first.uid])
    multiple_id = insert_sweep_group!("Multiple summary #{unique}", [first.uid, second.uid])

    singleton_queries =
      capture_repo_queries(fn ->
        {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/#{singleton_id}/edit")
        assert has_element?(view, "#sweep-agent-assignment-summary", first.name)
      end)

    assert Enum.count(singleton_queries, &agent_query?/1) == 1

    multiple_queries =
      capture_repo_queries(fn ->
        {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/#{multiple_id}/edit")
        assert has_element?(view, "#sweep-agent-assignment-summary", "2 selected agents")
      end)

    refute Enum.any?(multiple_queries, &agent_query?/1)
  end

  test "list and detail summaries resolve singleton names and mark stale UIDs unavailable", %{
    conn: conn
  } do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])
    first = agent_fixture(gateway, %{uid: "list-summary-one-#{unique}", name: "List summary one #{unique}"})
    second = agent_fixture(gateway, %{uid: "list-summary-two-#{unique}", name: "List summary two #{unique}"})
    stale_uid = "list-summary-stale-#{unique}"

    first_id = insert_sweep_group!("List singleton one #{unique}", [first.uid])
    second_id = insert_sweep_group!("List singleton two #{unique}", [second.uid])
    stale_id = insert_sweep_group!("List stale #{unique}", [stale_uid])
    all_id = insert_sweep_group!("List all #{unique}", [])
    multiple_id = insert_sweep_group!("List multiple #{unique}", [first.uid, second.uid])

    list_queries =
      capture_repo_queries(fn ->
        {:ok, list_view, _html} = live(conn, ~p"/settings/networks")

        assert has_element?(
                 list_view,
                 "[data-sweep-group-assignment='#{first_id}']",
                 first.name
               )

        assert has_element?(
                 list_view,
                 "[data-sweep-group-assignment='#{second_id}']",
                 second.name
               )

        stale_summary =
          render(element(list_view, "[data-sweep-group-assignment='#{stale_id}']"))

        assert stale_summary =~ stale_uid
        assert stale_summary =~ "Unavailable"
        assert has_element?(list_view, "[data-sweep-group-assignment='#{all_id}']", "All agents")
        assert has_element?(list_view, "[data-sweep-group-assignment='#{multiple_id}']", "2 selected")
      end)

    assert Enum.count(list_queries, &agent_query?/1) == 1

    {:ok, known_detail, _html} = live(conn, ~p"/settings/networks/groups/#{first_id}")
    assert has_element?(known_detail, "#sweep-group-assignment-summary", first.name)

    {:ok, stale_detail, _html} = live(conn, ~p"/settings/networks/groups/#{stale_id}")
    stale_detail_summary = render(element(stale_detail, "#sweep-group-assignment-summary"))
    assert stale_detail_summary =~ stale_uid
    assert stale_detail_summary =~ "Unavailable"
  end

  test "list and detail show each agent's acknowledged lease horizon", %{conn: conn} do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])

    agent =
      agent_fixture(gateway, %{uid: "lease-horizon-#{unique}", name: "Lease horizon #{unique}"})

    group_id = insert_sweep_group!("Lease horizon #{unique}", [agent.uid])
    insert_lease_delivery!(group_id, agent.uid)
    other_group_id = insert_sweep_group!("Other lease horizon #{unique}", [agent.uid])
    insert_lease_delivery!(other_group_id, agent.uid)

    {:ok, list_view, _html} = live(conn, ~p"/settings/networks")

    assert has_element?(
             list_view,
             "[data-sweep-lease-horizon='#{group_id}']",
             "2d left"
           )

    assert has_element?(
             list_view,
             "[data-sweep-lease-horizon='#{other_group_id}']",
             "2d left"
           )

    render_patch(list_view, ~p"/settings/networks/groups/#{group_id}")

    assert has_element?(list_view, "#sweep-lease-horizons-#{group_id}", "Current")

    assert has_element?(
             list_view,
             "[data-sweep-lease-agent='#{agent.uid}'][data-sweep-lease-status='acknowledged']",
             agent.name
           )

    assert has_element?(
             list_view,
             "[data-sweep-lease-agent='#{agent.uid}'] [id^='sweep-lease-slots-']",
             ~r/\A\s*7\s*\z/
           )

    render_patch(list_view, ~p"/settings/networks")

    assert has_element?(
             list_view,
             "[data-sweep-lease-horizon='#{other_group_id}']",
             "2d left"
           )

    refute has_element?(
             list_view,
             "[data-sweep-lease-horizon='#{other_group_id}']",
             "Not leased"
           )

    assert has_element?(
             list_view,
             "[data-sweep-lease-horizon='#{group_id}']",
             "2d left"
           )
  end

  test "selected view renders a stale UID as unavailable and allows removing it", %{conn: conn} do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])
    stale = agent_fixture(gateway, %{uid: "stale-picker-#{unique}", name: "Stale picker #{unique}"})

    group_id = insert_sweep_group!("Stale group #{unique}", [stale.uid])

    SQL.query!(
      Repo,
      "DELETE FROM platform.ocsf_agents WHERE uid = $1",
      [stale.uid]
    )

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/#{group_id}/edit")
    view |> element("#sweep-agent-picker-trigger") |> render_click()
    view |> element("#sweep-agent-picker-selected-tab") |> render_click()

    assert has_element?(
             view,
             "[data-agent-picker-uid='#{stale.uid}'][data-agent-unavailable='true']"
           )

    view
    |> element("button[phx-click='agent_picker_remove'][phx-value-uid='#{stale.uid}']")
    |> render_click()

    refute has_element?(view, "[data-agent-picker-uid='#{stale.uid}']")
  end

  test "browse page renders at most fifty agents and truthful boundary pagination", %{conn: conn} do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])

    for index <- 1..51 do
      agent_fixture(gateway, %{
        uid: "bounded-picker-#{unique}-#{String.pad_leading(Integer.to_string(index), 2, "0")}",
        name: "Bounded picker #{unique} #{String.pad_leading(Integer.to_string(index), 2, "0")}"
      })
    end

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/new")
    view |> element("#sweep-agent-picker-trigger") |> render_click()

    view
    |> element("#sweep-agent-picker-search")
    |> render_keyup(%{"value" => "bounded picker #{unique}"})

    document = view |> render() |> LazyHTML.from_fragment()
    assert document |> LazyHTML.query("[data-agent-picker-row]") |> LazyHTML.to_tree() |> length() == 50
    assert has_element?(view, "button[aria-label='Previous agents page'][disabled]")
    assert has_element?(view, "button[aria-label='Next agents page']:not([disabled])")

    view |> element("button[aria-label='Next agents page']") |> render_click()
    document = view |> render() |> LazyHTML.from_fragment()
    assert document |> LazyHTML.query("[data-agent-picker-row]") |> LazyHTML.to_tree() |> length() == 1
    assert has_element?(view, "button[aria-label='Next agents page'][disabled]")
    assert has_element?(view, "button[aria-label='Previous agents page']:not([disabled])")
  end

  test "renders new scanner profile form", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/settings/networks/profiles/new")

    assert html =~ "New Scanner Profile"
    assert html =~ "Sweep Modes"
    assert html =~ "Banner grab"
    assert html =~ "Outbound traffic preview"
    assert html =~ "form[banner_grab][ports][ssh]"
  end

  test "banner grab protocol checkboxes stay selected after validate", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings/networks/profiles/new")

    html =
      lv
      |> form("#scanner-profile-form", %{
        "form" => %{
          "name" => "Banner Draft",
          "banner_grab" => %{
            "enabled" => "true",
            "protocols" => ["ssh", "http"]
          }
        }
      })
      |> render_change()

    assert html =~ ~s(name="form[banner_grab][enabled]")
    assert html =~ ~s(value="ssh")
    assert html =~ ~s(value="http")
    assert html =~ "checked"
  end

  test "saves banner grab controls on scanner profile", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])
    name = "Banner Profile #{unique}"

    {:ok, lv, _html} = live(conn, ~p"/settings/networks/profiles/new")

    lv
    |> form("#scanner-profile-form", %{
      "form" => %{
        "name" => name,
        "description" => "",
        "ports" => "22, 80",
        "concurrency" => "50",
        "timeout" => "3s",
        "sweep_modes" => ["icmp", "tcp"],
        "enabled" => "true",
        "banner_grab" => %{
          "enabled" => "true",
          "protocols" => ["ssh", "http"],
          "ports" => %{"ssh" => "22", "http" => "80, 443", "ntp" => "123"},
          "connect_timeout_ms" => "1500",
          "read_timeout_ms" => "1200",
          "max_banner_bytes" => "2048",
          "max_concurrency_per_host" => "2",
          "max_global_concurrency" => "64",
          "max_probe_rate_per_second" => "100",
          "max_candidate_queue" => "4096",
          "match_batch_size" => "128",
          "match_batch_max_bytes" => "524288",
          "min_reprobe_interval_s" => "3600",
          "per_host_rate_limit_ms" => "50"
        }
      }
    })
    |> render_submit()

    profile =
      SweepProfile
      |> Ash.read!(scope: scope)
      |> Enum.find(&(&1.name == name))

    assert profile.banner_grab.enabled
    assert Enum.sort(profile.banner_grab.protocols) == [:http, :ssh]
    assert profile.banner_grab.ports["ssh"] == [22]
    assert profile.banner_grab.ports["http"] == [80, 443]
    refute Map.has_key?(profile.banner_grab.ports, "ntp")
    assert profile.banner_grab.connect_timeout_ms == 1_500
    assert profile.banner_grab.max_global_concurrency == 64
  end

  test "lists discovery jobs on the discovery tab", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "Discovery #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, _lv, html} = live(conn, ~p"/settings/networks/discovery")

    assert html =~ "Discovery Jobs"
    assert html =~ job.name
  end

  test "discovery job form lists mapper-capable agents", %{conn: conn} do
    gateway = gateway_fixture()
    agent = agent_fixture(gateway, %{uid: "agent-mapper", capabilities: ["mapper"]})

    {:ok, lv, _html} = live(conn, ~p"/settings/networks/discovery/new")

    assert has_element?(lv, "select[name='mapper_job[agent_id]']")
    assert has_element?(lv, "option[value='#{agent.uid}']")

    assigns = live_assigns(lv)
    refute Map.has_key?(assigns, :agents)
    assert Enum.any?(assigns.mapper_agents, &(&1.uid == agent.uid))
  end

  test "discovery list and mapper forms lazily load bounded mapper agent options", %{
    conn: conn,
    scope: scope
  } do
    gateway = gateway_fixture()
    unique = System.unique_integer([:positive])

    mapper =
      agent_fixture(gateway, %{
        uid: "lazy-mapper-#{unique}",
        name: "Lazy mapper #{unique}",
        capabilities: ["mapper"]
      })

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{
        name: "Lazy mapper job #{unique}",
        agent_id: mapper.uid
      })
      |> Ash.create(scope: scope)

    for path <- [
          ~p"/settings/networks/discovery",
          ~p"/settings/networks/discovery/new",
          ~p"/settings/networks/discovery/#{job.id}/edit"
        ] do
      {:ok, view, _html} = live(conn, path)
      assigns = live_assigns(view)

      refute Map.has_key?(assigns, :agents)
      assert length(assigns.mapper_agents) <= 51
      assert Enum.any?(assigns.mapper_agents, &(&1.uid == mapper.uid))
    end
  end

  @tag :mapper_seeds
  test "a discovery job can return to any collector in its partition", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])
    mapper = agent_fixture(gateway_fixture(), %{uid: "assigned-mapper-#{unique}", capabilities: ["mapper"]})

    {:ok, job} =
      Ash.create(MapperJob, %{name: "Assigned #{unique}", agent_id: mapper.uid}, action: :create, scope: scope)

    for {input, expected} <- [{%{"description" => "Example"}, mapper.uid}, {%{"agent_id" => ""}, nil}] do
      {:ok, edit, _html} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
      edit |> form("#mapper-job-form", %{"mapper_job" => input}) |> render_submit()
      assert Ash.get!(MapperJob, job.id, scope: scope).agent_id == expected
    end
  end

  test "an SNMP discovery job without its own credential is flagged until one is chosen", %{
    conn: conn,
    scope: scope
  } do
    unique = System.unique_integer([:positive])

    {:ok, secret} =
      NetworkCredentialSecret
      |> Ash.Changeset.for_create(:create, %{
        name: "Site 01 SNMP #{unique}",
        provider: "snmp",
        credential_kind: :snmp,
        secret_payload: ~s({"community":"example-community"})
      })
      |> Ash.create(scope: scope)

    {:ok, snmp_job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "SNMP #{unique}", discovery_mode: :snmp})
      |> Ash.create(scope: scope)

    {:ok, api_job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "API #{unique}", discovery_mode: :api})
      |> Ash.create(scope: scope)

    {:ok, list, _html} = live(conn, ~p"/settings/networks/discovery")
    assert has_element?(list, "#mapper-job-#{snmp_job.id}-snmp-credential-missing")
    refute has_element?(list, "#mapper-job-#{api_job.id}-snmp-credential-missing")

    {:ok, edit, _html} = live(conn, ~p"/settings/networks/discovery/#{snmp_job.id}/edit")
    assert has_element?(edit, "#mapper-job-snmp-credential-warning")

    assert has_element?(
             edit,
             "select[name='mapper_job[snmp_credential_secret_id]'] option[value='#{secret.id}']"
           )

    edit
    |> form("#mapper-job-form", %{"mapper_job" => %{"snmp_credential_secret_id" => secret.id}})
    |> render_submit()

    assert Ash.get!(MapperJob, snmp_job.id, scope: scope).snmp_credential_secret_id == secret.id

    {:ok, list, _html} = live(conn, ~p"/settings/networks/discovery")
    refute has_element?(list, "#mapper-job-#{snmp_job.id}-snmp-credential-missing")
  end

  @tag :mapper_seeds
  test "a forged preview event requires network management permission" do
    user = %{role: :viewer} |> AccountsFixtures.user_fixture() |> grant_permissions(["networks.sweeps.view"])

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        current_scope: Scope.for_user(user),
        show_mapper_form: :new_mapper_job,
        flash: %{},
        mapper_seed_preview: nil
      }
    }

    assert {:noreply, denied} =
             ServiceRadarWebNGWeb.Settings.NetworksLive.Index.EventHandlers.Mapper.handle_event(
               "preview_mapper_seeds",
               %{},
               socket
             )

    assert denied.assigns.flash["error"] =~ "not authorized"
    assert is_nil(denied.assigns.mapper_seed_preview)
  end

  @tag :mapper_seeds
  test "preview uses the unsaved inputs, leaves inventory unchanged and clears on edits", %{conn: conn, scope: scope} do
    name = "Example preview #{Ash.UUID.generate()}"
    {:ok, job} = Ash.create(MapperJob, %{name: name, options: %{"recursive" => "true"}}, action: :create, scope: scope)
    {:ok, edit, _html} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")

    query = ~s(in:agents status:connected host:"unused-#{job.id}.example.org")

    input = %{
      "mapper_job" => %{"seed_query" => query},
      "seeds" => "192.0.2.46\n192.0.2.46,2001:db8::9"
    }

    edit |> form("#mapper-job-form", input) |> render_change()
    edit |> element("#preview-mapper-seeds") |> render_click()
    render_async(edit, 15_000)
    assert has_element?(edit, "#mapper-seed-preview", "2 manual")
    assert has_element?(edit, "#mapper-seed-preview", "1 duplicate")
    assert has_element?(edit, "#mapper-seed-preview li", "192.0.2.46")
    unchanged = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds])
    assert unchanged.seeds == []
    assert unchanged.options == job.options

    invalid = put_in(input, ["mapper_job", "seed_query"], "in:devices limit:1")
    edit |> form("#mapper-job-form", invalid) |> render_change()
    refute has_element?(edit, "#mapper-seed-preview li")
    edit |> element("#preview-mapper-seeds") |> render_click()
    render_async(edit, 15_000)
    assert has_element?(edit, "#mapper-seed-preview [role=alert]", "limit:1")
    edit |> form("#mapper-job-form", invalid) |> render_submit()
    assert has_element?(edit, "#flash-error", "limit:1")
    assert Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds]).seeds == []

    edit |> form("#mapper-job-form", input) |> render_submit()
    saved = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds])

    assert Map.take(saved.options, ["recursive", "seed_query"]) ==
             Map.put(job.options, "seed_query", query)

    assert Enum.sort(Enum.map(saved.seeds, & &1.seed)) == ["192.0.2.46", "2001:db8::9"]
    {:ok, list, _} = live(conn, ~p"/settings/networks/discovery")
    assert has_element?(list, "#mapper-job-#{job.id}-source", "Manual + SRQL")
    {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
    assert has_element?(edit, "textarea[name='mapper_job[seed_query]']", query)
    edit |> form("#mapper-job-form", %{"mapper_job" => %{"seed_query" => ""}}) |> render_submit()
    cleared = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds])
    refute Map.has_key?(cleared.options, "seed_query")
    assert cleared.options["recursive"] == "true"
    assert Enum.sort(Enum.map(cleared.seeds, & &1.seed)) == ["192.0.2.46", "2001:db8::9"]
  end

  @tag :mapper_seeds
  test "preview explains why an inactive device is excluded", %{conn: conn, scope: scope} do
    {:ok, job} =
      Ash.create(MapperJob, %{name: "Example inactive #{Ash.UUID.generate()}"}, action: :create, scope: scope)

    hostname = "target-#{job.id}.example.org"
    now = DateTime.utc_now()

    Ash.create!(
      Device,
      %{
        uid: "sr:" <> Ash.UUID.generate(),
        partition: "default",
        ip: "198.18.0.2",
        hostname: hostname,
        type_id: 10,
        is_active: false,
        created_time: now,
        modified_time: now
      },
      action: :create,
      actor: SystemActor.system(:test)
    )

    query = ~s(in:devices hostname:"#{hostname}" include_inactive:true)
    {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
    edit |> form("#mapper-job-form", %{"mapper_job" => %{"seed_query" => query}}) |> render_change()
    edit |> element("#preview-mapper-seeds") |> render_click()
    render_async(edit, 15_000)
    assert has_element?(edit, "#mapper-seed-preview", "0 seeds")
    assert has_element?(edit, "#mapper-seed-preview li", "Device is marked inactive")
  end

  @tag :mapper_seeds
  test "an operator edits the query without losing the manual list or an enabled job's targets", %{scope: scope} do
    operator = Scope.for_user(AccountsFixtures.user_fixture(%{role: :operator}))
    {:ok, job} = Ash.create(MapperJob, %{name: "Example edit #{Ash.UUID.generate()}"}, action: :create, scope: scope)
    query = ~s(in:devices hostname:"unused-#{job.id}.example.org")

    save = fn query, seeds, editor ->
      ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperPersistence.save_mapper_job(
        Ash.get!(MapperJob, job.id, scope: scope),
        %{"seed_query" => query},
        seeds,
        %{},
        %{},
        editor
      )
    end

    stored = fn -> Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds]) end

    assert {:ok, _} = save.("", ["192.0.2.51"], operator)
    [original] = stored.().seeds
    assert {:ok, _} = save.(query, ["192.0.2.51", "192.0.2.52"], operator)
    assert original.id in Enum.map(stored.().seeds, & &1.id)

    assert {:error, _} = save.(query, ["192.0.2.52"], operator)
    assert {:error, _} = save.("", [], scope)
    unchanged = stored.()
    assert unchanged.options["seed_query"] == query
    assert Enum.sort(Enum.map(unchanged.seeds, & &1.seed)) == ["192.0.2.51", "192.0.2.52"]

    assert {:ok, _} = save.(query, [], scope)
    assert {:ok, _} = save.("", ["198.51.100.8"], operator)
    restored = stored.()
    refute Map.has_key?(restored.options, "seed_query")
    assert Enum.map(restored.seeds, & &1.seed) == ["198.51.100.8"]
  end

  @tag :mapper_seeds
  test "an operator edits a job with stored credentials, but not where they go", %{conn: conn, scope: scope} do
    suffix = Ash.UUID.generate()

    [snmp, unifi] =
      for {provider, kind} <- [{"snmp", :snmp}, {"unifi", :api_token}] do
        attrs = %{
          name: "Example #{provider} #{suffix}",
          provider: provider,
          credential_kind: kind,
          secret_payload: "example-payload"
        }

        Ash.create!(NetworkCredentialSecret, attrs, action: :create, scope: scope)
      end

    attrs = %{name: "Example #{suffix}", snmp_credential_secret_id: snmp.id}
    job = Ash.create!(MapperJob, attrs, action: :create, scope: scope)

    controller = %{
      mapper_job_id: job.id,
      name: "Example",
      base_url: "https://controller.example.com",
      credential_secret_id: unifi.id
    }

    Ash.create!(MapperUnifiController, controller, action: :create, scope: scope)

    stored = fn ->
      job = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds, :unifi_controllers])
      [unifi] = job.unifi_controllers
      {Enum.map(job.seeds, & &1.seed), unifi.name, unifi.base_url, unifi.credential_secret_id}
    end

    {[], "Example", base_url, _} = stored.()
    conn = log_in_user(conn, AccountsFixtures.user_fixture(%{role: :operator}))

    submit = fn input ->
      {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
      edit |> form("#mapper-job-form", input) |> render_submit()
      edit
    end

    submit.(%{"unifi" => %{"name" => "Renamed"}})
    assert stored.() == {[], "Renamed", base_url, unifi.id}

    for input <- [
          %{"unifi" => %{"base_url" => "https://other.example.com"}},
          %{"seeds" => "192.0.2.61"}
        ] do
      assert has_element?(submit.(input), "#flash-error", "needs permission to manage credentials")
      assert stored.() == {[], "Renamed", base_url, unifi.id}
    end
  end

  @tag :mapper_seeds
  test "an editor opened before another change cannot overwrite it", %{conn: conn, scope: scope} do
    name = "Example tabs #{Ash.UUID.generate()}"
    query = ~s(in:devices hostname:"unused-#{Ash.UUID.generate()}.example.org")
    attrs = %{name: name, enabled: false, options: %{"seed_query" => query}}
    {:ok, job} = Ash.create(MapperJob, attrs, action: :create, scope: scope)

    open = fn ->
      {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
      edit
    end

    stored = fn ->
      job = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds])
      {job.enabled, job.options["seed_query"], Enum.map(job.seeds, & &1.seed)}
    end

    submit = fn edit, input -> edit |> form("#mapper-job-form", input) |> render_submit() end
    clear = %{"mapper_job" => %{"seed_query" => ""}}

    before_seed = open.()
    submit.(open.(), %{"seeds" => "192.0.2.56"})
    assert stored.() == {false, query, ["192.0.2.56"]}
    submit.(before_seed, %{"seeds" => "192.0.2.57"})
    assert has_element?(before_seed, "#flash-error", "Reload it")
    assert stored.() == {false, query, ["192.0.2.56"]}

    before_enable = open.()
    {:ok, list, _} = live(conn, ~p"/settings/networks/discovery")
    render_click(list, "toggle_mapper_job", %{"id" => job.id})
    assert stored.() == {true, query, ["192.0.2.56"]}
    submit.(before_enable, clear)
    assert has_element?(before_enable, "#flash-error", "Reload it")
    assert stored.() == {true, query, ["192.0.2.56"]}

    submit.(open.(), clear)
    assert stored.() == {true, nil, ["192.0.2.56"]}
  end

  @tag :mapper_seeds
  test "an editor opened before a controller change cannot restore the old controller", %{conn: conn, scope: scope} do
    suffix = Ash.UUID.generate()
    query = ~s(in:devices hostname:"unused-#{suffix}.example.org")
    attrs = %{name: "Example controllers #{suffix}", discovery_mode: :api}
    {:ok, job} = Ash.create(MapperJob, attrs, action: :create, scope: scope)

    for {resource, login} <- [
          {MapperUnifiController, %{api_key: "example-key"}},
          {MapperMikrotikController, %{username: "example-reader", password: "example-password"}}
        ] do
      attrs = Map.merge(login, %{mapper_job_id: job.id, name: "Example", base_url: "https://old.example.com"})
      Ash.create!(resource, attrs, action: :create, scope: scope)
    end

    open = fn ->
      {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
      edit
    end

    stored = fn ->
      job = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds, :unifi_controllers, :mikrotik_controllers])
      [unifi] = job.unifi_controllers
      [mikrotik] = job.mikrotik_controllers
      {job.options["seed_query"], Enum.map(job.seeds, & &1.seed), unifi.name, mikrotik.name}
    end

    submit = fn edit, input -> edit |> form("#mapper-job-form", input) |> render_submit() end
    selector = %{"mapper_job" => %{"seed_query" => query}, "seeds" => "192.0.2.58"}

    for {changed, expected} <- [
          {"unifi", {nil, [], "New unifi", "Example"}},
          {"mikrotik", {nil, [], "New unifi", "New mikrotik"}}
        ] do
      stale = open.()
      submit.(open.(), %{changed => %{"name" => "New #{changed}"}})
      assert stored.() == expected
      submit.(stale, selector)
      assert has_element?(stale, "#flash-error", "Reload it")
      assert stored.() == expected
    end

    submit.(open.(), selector)
    assert stored.() == {query, ["192.0.2.58"], "New unifi", "New mikrotik"}
  end

  @tag :mapper_seeds
  test "preview and save accept 64 KiB of encoded seeds and refuse one more byte", %{conn: conn, scope: scope} do
    {:ok, job} = Ash.create(MapperJob, %{name: "Example size #{Ash.UUID.generate()}"}, action: :create, scope: scope)
    {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
    hostname = "target-#{job.id}.example.org"
    query = ~s(in:devices hostname:"#{hostname}")
    matched = "198.18.0.1"
    names = for n <- 1..43, do: "host#{n}." <> String.duplicate("a", 1_500)

    encoded =
      ~s({"discovery_id":"#{Ash.UUID.generate()}","job_id":"#{job.id}","job_name":"#{job.name}","seeds":[) <>
        Enum.map_join(names ++ ["", matched], ",", &~s("#{&1}")) <> "]}"

    padding = String.duplicate("b", 65_536 - byte_size(encoded))
    now = DateTime.utc_now()

    Ash.create!(
      Device,
      %{
        uid: "sr:" <> Ash.UUID.generate(),
        partition: "default",
        ip: matched,
        hostname: hostname,
        type_id: 10,
        created_time: now,
        modified_time: now
      },
      action: :create,
      actor: SystemActor.system(:test)
    )

    preview = fn seeds ->
      input = %{"mapper_job" => %{"seed_query" => query}, "seeds" => Enum.join(seeds, "\n")}
      edit |> form("#mapper-job-form", input) |> render_change()
      edit |> element("#preview-mapper-seeds") |> render_click()
      render_async(edit, 15_000)
      input
    end

    oversized = preview.(names ++ [padding <> "b"])
    assert has_element?(edit, "#mapper-seed-preview [role=alert]", "size limit")
    edit |> form("#mapper-job-form", oversized) |> render_submit()
    assert has_element?(edit, "#flash-error", "size limit")
    unchanged = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds])
    assert {unchanged.options, unchanged.seeds} == {job.options, []}

    fitting = preview.(names ++ [padding])
    refute has_element?(edit, "#mapper-seed-preview [role=alert]")
    assert has_element?(edit, "#mapper-seed-preview", "45 seeds")
    edit |> form("#mapper-job-form", fitting) |> render_submit()
    saved = Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds])
    assert saved.options["seed_query"] == query
    assert Enum.sort(Enum.map(saved.seeds, & &1.seed)) == Enum.sort(names ++ [padding])
  end

  @tag :mapper_seeds
  test "the editor keeps the submitted seed order across reorder, insert and removal", %{conn: conn, scope: scope} do
    {:ok, job} = Ash.create(MapperJob, %{name: "Example order #{Ash.UUID.generate()}"}, action: :create, scope: scope)
    stored = fn -> Ash.get!(MapperJob, job.id, scope: scope, load: [:seeds]) end
    ids = fn -> Map.new(stored.().seeds, &{&1.seed, &1.id}) end

    submit = fn seeds ->
      {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
      edit |> form("#mapper-job-form", %{"seeds" => Enum.join(seeds, "\n")}) |> render_submit()
      MapperTargets.manual_seeds(stored.())
    end

    [a, b, c] = ["192.0.2.53", "192.0.2.54", "192.0.2.55"]
    assert submit.([a, b]) == [a, b]
    original = ids.()
    assert submit.([b, a]) == [b, a]
    assert ids.() == original
    assert submit.([c, b, a]) == [c, b, a]
    assert Map.take(ids.(), [a, b]) == original
    assert submit.([c, a]) == [c, a]

    {:ok, _, html} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")
    assert html =~ ~r/192\.0\.2\.55\s+192\.0\.2\.53/
    refute html =~ b
  end

  @tag :mapper_seeds
  test "enabling a job without targets explains the problem and leaves it paused", %{conn: conn, scope: scope} do
    attrs = %{name: "Example paused #{Ash.UUID.generate()}", enabled: false}
    {:ok, job} = Ash.create(MapperJob, attrs, action: :create, scope: scope)
    {:ok, list, _} = live(conn, ~p"/settings/networks/discovery")

    html = render_click(list, "toggle_mapper_job", %{"id" => job.id})
    assert html =~ "Add a manual IP address or network"
    refute html =~ "Ash.Error"
    refute Ash.get!(MapperJob, job.id, scope: scope).enabled
  end

  @tag :mapper_seeds
  test "a new query-only job saves without materializing or starting a scan", %{conn: conn, scope: scope} do
    name = "Example selector #{Ash.UUID.generate()}"
    {:ok, edit, _} = live(conn, ~p"/settings/networks/discovery/new")
    query = ~s(in:devices hostname:"unmatched-#{Ash.UUID.generate()}.example.org")
    input = %{"mapper_job" => %{"name" => name, "seed_query" => query, "discovery_mode" => "snmp"}}
    edit |> form("#mapper-job-form", input) |> render_change()
    edit |> element("#preview-mapper-seeds") |> render_click()
    render_async(edit, 15_000)
    assert has_element?(edit, "#mapper-seed-preview", "No eligible targets")
    edit |> form("#mapper-job-form", input) |> render_submit()
    saved = Ash.get!(MapperJob, %{name: name}, scope: scope, load: [:seeds])
    assert saved.options["seed_query"] == query
    assert saved.seeds == []
    assert is_nil(saved.last_run_at)
    {:ok, list, _} = live(conn, ~p"/settings/networks/discovery")
    assert has_element?(list, "#mapper-job-#{saved.id}-source", "SRQL query")
  end

  test "discovery job form renders mikrotik api fields", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/settings/networks/discovery/new")

    assert html =~ "MikroTik RouterOS"
    assert has_element?(lv, "input[name='mikrotik[base_url]']")
    assert has_element?(lv, "input[name='mikrotik[username]']")
    assert has_element?(lv, "input[name='mikrotik[password]']")
  end

  test "discovery job table includes run now action", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "Discovery #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, lv, _html} = live(conn, ~p"/settings/networks/discovery")

    assert has_element?(lv, "#run-mapper-job-#{job.id}")
  end

  test "run now shows an actionable validation message when the partition has no online mapper", %{
    conn: conn,
    scope: scope
  } do
    ensure_process_registry!()
    assert ProcessRegistry.registry_present?()
    unique = System.unique_integer([:positive])

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{
        name: "Offline Discovery #{unique}",
        partition: "empty-mapper-#{unique}",
        enabled: false
      })
      |> Ash.create(scope: scope)

    {:ok, lv, _html} = live(conn, ~p"/settings/networks/discovery")

    html =
      lv
      |> element("#run-mapper-job-#{job.id}")
      |> render_click()

    message =
      "Failed to run discovery job: No online mapper-capable agent is available for this discovery job. " <>
        "Connect one in the selected partition or assign an online mapper agent, then try again."

    assert has_element?(lv, ~s(#flash-error[data-toast-message="#{message}"]))

    refute html =~ "Ash.Error"
  end

  test "shows masked placeholders for stored controller credentials", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "Discovery #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, _controller} =
      MapperUnifiController
      |> Ash.Changeset.for_create(:create, %{
        name: "unifi-#{unique}",
        base_url: "https://controller.example",
        api_key: "api-secret",
        mapper_job_id: job.id
      })
      |> Ash.create(scope: scope)

    {:ok, lv, html} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")

    assert html =~ "API key stored"
    refute has_element?(lv, "input[name='unifi[api_key]']")
    assert has_element?(lv, "select[name='unifi[credential_secret_id]'] option", "Use rules, then stored key")
    assert has_element?(lv, "a[href='/settings/networks/credentials']", "Manage UniFi Network keys and rules")
    refute html =~ "api-secret"
  end

  test "shows masked placeholders for stored mikrotik credentials", %{conn: conn, scope: scope} do
    unique = System.unique_integer([:positive])

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "Discovery #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, _controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(:create, %{
        name: "mikrotik-#{unique}",
        base_url: "https://router.example/rest",
        username: "admin",
        password: "router-secret",
        mapper_job_id: job.id
      })
      |> Ash.create(scope: scope)

    {:ok, lv, html} = live(conn, ~p"/settings/networks/discovery/#{job.id}/edit")

    assert html =~ "Password stored"
    assert has_element?(lv, "input[name='mikrotik[password]'][placeholder='stored']")
    assert has_element?(lv, "input[name='mikrotik[username]'][value='admin']")
  end

  defp register_and_log_in_admin_user(%{conn: conn}) do
    user = AccountsFixtures.user_fixture(%{role: :admin})
    scope = Scope.for_user(user)

    %{conn: log_in_user(conn, user), user: user, scope: scope}
  end

  defp ensure_mikrotik_table! do
    SQL.query!(
      Repo,
      """
      CREATE TABLE IF NOT EXISTS platform.mapper_mikrotik_controllers (
        id uuid PRIMARY KEY,
        name text,
        base_url text NOT NULL,
        username text NOT NULL,
        encrypted_password bytea,
        insecure_skip_verify boolean NOT NULL DEFAULT false,
        mapper_job_id uuid NOT NULL,
        inserted_at timestamp(6) without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
        updated_at timestamp(6) without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc')
      )
      """,
      []
    )
  end

  defp live_assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp put_canceller(canceller), do: Application.put_env(:serviceradar_web_ng, :sweep_execution_canceller, canceller)

  defp open_active_scans(lv) do
    lv
    |> element("button[phx-value-tab='active_scans']")
    |> render_click()
  end

  defp running_sweep_execution!(scope, label) do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Running #{label} #{unique}"})
      |> Ash.create(scope: scope)

    {:ok, execution} =
      SweepGroupExecution
      |> Ash.Changeset.for_create(:start, %{sweep_group_id: group.id, agent_id: "agent-#{label}-#{unique}"})
      |> Ash.create(scope: scope)

    {group, execution}
  end

  defp fail_version_actor_ids(execution_id) do
    %{rows: rows} =
      SQL.query!(
        Repo,
        """
        SELECT actor_id FROM platform.sweep_group_execution_versions
        WHERE version_source_id = ($1::text)::uuid AND version_action_name = 'fail'
        """,
        [execution_id]
      )

    List.flatten(rows)
  end

  defp agent_command_count(agent_id) do
    %{rows: [[count]]} =
      SQL.query!(Repo, "SELECT count(*) FROM platform.agent_commands WHERE agent_id = $1", [agent_id])

    count
  end

  defp grant_permissions(user, permissions) do
    unique = System.unique_integer([:positive])

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Networks LiveView #{unique}",
          description: "Test profile for Networks LiveView permissions",
          permissions: permissions
        },
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    updated =
      user
      |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: system_actor())
      |> Ash.update!()

    RBAC.clear_process_cache()
    RBAC.Cache.put(updated.id, %ServiceRadar.Identity.RBAC.AuthorizationContext{permissions: MapSet.new(permissions)})

    updated
  end

  defp insert_sweep_group!(name, agent_ids) do
    %{rows: [[id]]} =
      SQL.query!(
        Repo,
        "INSERT INTO platform.sweep_groups (name, agent_ids) VALUES ($1, $2::text[]) RETURNING id::text",
        [name, agent_ids]
      )

    id
  end

  defp insert_lease_delivery!(group_id, agent_id) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    acknowledged_through = DateTime.shift(now, second: 48 * 3600 + 30 * 60)
    digest = String.duplicate("a", 64)

    SQL.query!(
      Repo,
      """
      INSERT INTO platform.sweep_lease_deliveries (
        producer_assignment_id,
        sweep_group_id,
        agent_id,
        lease_id,
        lease_issued_at,
        delivered_window_end,
        delivered_high_water,
        delivered_payload_sha256,
        delivered_at,
        acked_payload_sha256,
        ack_installed,
        acked_through,
        acked_slot_count,
        acked_at
      ) VALUES ($1::uuid, $2::uuid, $3, $4::uuid, $5, $6, $6, $7, $5, $7, TRUE, $6, 7, $5)
      """,
      [
        Ecto.UUID.dump!(Ecto.UUID.generate()),
        Ecto.UUID.dump!(group_id),
        agent_id,
        Ecto.UUID.dump!(Ecto.UUID.generate()),
        now,
        acknowledged_through,
        digest
      ]
    )
  end

  defp capture_repo_queries(fun) do
    handler_id = {__MODULE__, :repo_query, System.unique_integer([:positive])}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:service_radar, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(test_pid, {:networks_repo_query, metadata.query})
      end,
      nil
    )

    try do
      fun.()
      drain_repo_queries([])
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_repo_queries(queries) do
    receive do
      {:networks_repo_query, query} -> drain_repo_queries([query | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  defp agent_query?(query) do
    String.contains?(query, ~s(FROM "platform"."ocsf_agents"))
  end

  test "Inventory Cleanup page renders its form and queues a run", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings/networks/inventory-cleanup")

    assert has_element?(lv, "#device-cleanup-form")
    assert has_element?(lv, ~s(input[name="cleanup[source_retirement_guard_override]"]))

    lv
    |> element(~s(button[phx-click="run_cleanup_now"]))
    |> render_click()

    assert render(lv) =~ "Cleanup job queued"
  end

  test "the retired ?tab=cleanup deep link lands on the Inventory Cleanup page", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/settings/networks/inventory-cleanup"}}} =
             live(conn, ~p"/settings/networks?#{%{tab: "cleanup"}}")

    {:ok, lv, _html} =
      conn
      |> live(~p"/settings/networks?#{%{tab: "cleanup"}}")
      |> follow_redirect(conn)

    assert has_element?(lv, "#device-cleanup-form")
  end

  test "toggles deployment device availability transition events from the Sweep Groups tab", %{
    conn: conn,
    scope: scope
  } do
    unique = System.unique_integer([:positive])

    {:ok, _group} =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{
        name: "Availability Group #{unique}",
        emit_availability_events: true
      })
      |> Ash.create(scope: scope)

    Repo.query!("UPDATE platform.availability_settings SET transition_events = false WHERE singleton")

    {:ok, lv, _html} = live(conn, ~p"/settings/networks")

    assert has_element?(lv, "#availability-transition-events-panel")
    assert render(element(lv, "#availability-transition-events-status")) =~ "Disabled"
    assert has_element?(lv, "#availability-transition-events-muted-warning")

    lv
    |> element("#toggle-availability-transition-events")
    |> render_click()

    assert render(element(lv, "#availability-transition-events-status")) =~ "Enabled"
    refute has_element?(lv, "#availability-transition-events-muted-warning")

    assert %{rows: [[true]]} =
             Repo.query!("SELECT transition_events FROM platform.availability_settings WHERE singleton")

    lv
    |> element("#toggle-availability-transition-events")
    |> render_click()

    assert render(element(lv, "#availability-transition-events-status")) =~ "Disabled"
    assert has_element?(lv, "#availability-transition-events-muted-warning")

    assert %{rows: [[false]]} =
             Repo.query!("SELECT transition_events FROM platform.availability_settings WHERE singleton")
  end
end
